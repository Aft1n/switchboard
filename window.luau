local rendered_host
local arcs_sheet, arcs_at = nil, -math.huge
local last_structure = {}
local nav_at = -math.huge
-- Pane the user just clicked: its card stays highlighted for the one render that follows the
-- navigation, even if Tern reports focus on another pane of that tab by then.
local reveal_intent
local apply_navigation
local model = require("./model")
local keyboard = require("./keyboard")
local close_target = require("./close_target")
local agent_state = require("./agent_state")
local placement = require("./placement")
local view = require("./view")
local render_cache = require("./render_cache")
local progress = require("./progress")
local usage = require("./usage")
local subagents = require("./subagents")
local section_sizes = require("./section_sizes")
local terminal_agents = require("./terminal_agents")
local paths = require("./paths")
paths.configure(tern.runtime.os)
local quotas = {}
local quota_state = "Loading limits…"
local quota_at = -math.huge
local quota_busy = false
local quota_started_at
local quota_generation = 0
local quota_epoch, quota_epoch_at
local chrome_running, chrome_waiting, chrome_done, chrome_quota, chrome_quota_tone, chrome_key
local PROVIDER_LABELS = {anthropic="Claude", ["openai-codex"]="Codex", ["google-antigravity"]="Gemini", commandcode="Command"}
local enabled = tern.kv.get("enabled") ~= false
local retry_at = 0
local PLUGIN_ID = tern.plugin.id
local owned = {}
local pending = {}
local is_canvas = {}
local creating = {}
-- Re-send the tree for a moment after a reload or a newly created sidebar: the
-- block host may not be listening yet, and a deduped event would be lost forever.
local force_until = tern.now() + 5000
local ext={closing={},at=-math.huge,titles={}}
-- Pane titles look up by tab id; small and stable, so every sidebar can be named
-- without another native session call per pane.
function ext.title_map(projects)
	local map={}
	for _,project in projects or {} do
		for _,row in project.tabs or {} do
			local id=row.id
			if id and not map[id] then map[id]=project.name or row.name end
		end
	end
	return map
end
local active_sidebar
local width_seen = {}
local applied_share = {}
local last = {}
local function forget_pane(pane)
	last[pane]=nil; width_seen[pane]=nil; applied_share[pane]=nil; ext.titles[pane]=nil
	placement.owner.forget(pane)
end
local sidebar_snapshot
local sidebar_route
local changing = false
local ready = false
local clock
local activity_clock
local close_check
local activity = {}
local subagent_rows = tern.kv.get("subagent_rows") or {}
local status_reads={}
local completed_signals={}
local recency = tern.kv.get("agent_recency") or {next=0,panes={}}
-- Order moves on first sight and on real state transitions only; a snapshot or
-- transcript change never reshuffles the sidebar. Waiting-input sort keeps that
-- row on top regardless of the bump.
local selected_content
local visible_agents={}
local known_agent_tabs={}
local closing_empty_tabs={}
local closed_tabs_to_check={}
local jump_clock
local jump_after_close
local selected_workspace
local project_paths=tern.kv.get("project_paths") or {}
local agent_history_mod=require("./agent_history")
local agent_history=tern.kv.get("agent_history") or {}
local agent_sessions=require("./agent_sessions")
local executables=require("./executable")
local launchers=require("./launchers")
launchers.history = require("./tree_history")
ext.search,ext.autoclose=require("./search"),require("./autoclose")
local tern_bin=executables.tern_bin()
-- Tern's update cache: `state.json` names the installed build; a newer build folder there is downloaded and
-- waiting for a restart (the native "Update ready" chip reads the same place).
local update_ready, update_at = false, -math.huge
local function update_cache_dir()
	local home=paths.home(tern.getenv)
	if tern.runtime.os=="macos" then return home .. "/Library/Caches/Tern/updates" end
	if tern.runtime.os=="windows" then
		local appdata=tern.getenv("LOCALAPPDATA")
		if appdata and appdata~="" then return appdata .. "/Tern/updates" end
	end
	local xdg=tern.getenv("XDG_CACHE_HOME")
	return if xdg and xdg~="" then xdg .. "/tern/updates" else home .. "/.cache/tern/updates"
end
local function read_update()
	if tern.now()-update_at<60000 then return update_ready end
	update_at=tern.now()
	update_ready=false
	local ok,state=pcall(function() return tern.fs.read(update_cache_dir() .. "/state.json",65536) end)
	if not ok then return false end
	local decoded_ok,decoded=pcall(tern.json.decode,state)
	if not decoded_ok or type(decoded)~="table" then return false end
	-- `ready` is the build Tern downloaded and can install on restart; Tern writes it when the download finishes
	-- (leftover download folders without it are not updates).
	local ready=type(decoded.ready)=="table" and decoded.ready.id
	local installed=type(decoded.installed)=="table" and type(decoded.installed.release)=="table" and decoded.installed.release.id
	update_ready = type(ready)=="string" and ready~="" and ready~=installed
	return update_ready
end
local ovnfs_cached
local function ovnfs_bin()
	if ovnfs_cached then return ovnfs_cached end
	local override=tern.getenv("OVNFS_BIN")
	if override and override ~= "" then ovnfs_cached=override; return override end
	local home=tern.getenv("HOME") or ""
	local candidates={"/opt/homebrew/bin/ovnfs","/usr/local/bin/ovnfs"}
	if home ~= "" then table.insert(candidates,1,home .. "/.local/bin/ovnfs") end
	for _,path in candidates do if tern.fs.exists(path) then ovnfs_cached=path; return path end end
	ovnfs_cached="ovnfs"
	return ovnfs_cached
end
local pane_sessions={}
local session_at,session_busy=-math.huge,false
local project_colors=require("./project_colors")
local project_colors_store=tern.kv.get("project_colors") or {next=1,colors={}}
-- 36 color rules for the project slots; switchboard.css only carries the 1..6 fallback.
tern.css("project-colors", project_colors.css())
local refresh
local refresh_due, refresh_at = false, -math.huge
-- An unchanged view repaints at most every 10 s (the literals below): the only time-dependent card
-- text hides a completed todo after 10 minutes and quota countdowns are minute-grained, so the old
-- 2 s heartbeat was the plugin's main timer-budget trip.
-- Tern pauses the whole timer hook for 5 s..5 min after one callback runs over 50 ms; user paths must not wait on it.
local timer_paused = false
-- A card patch is only valid for a sidebar pane that saw the previous render: `synced` holds the render each pane last matched.
local render_seq, synced = 0, {}
-- An unchanged tree comes back as the same table; its JSON is reused instead of encoded again.
local last_tree, last_signature = nil, nil
-- Names the step that ran long. Tern pauses the whole timer hook when one callback passes 50 ms and its log
-- never says which; this logs a step over 40 ms (wall time, native calls included) and returns the new lap start.
local function lap(name, from)
	local now = tern.now()
	if now - from >= 40 then tern.log.warn("switchboard: slow " .. name .. " " .. tostring(now - from) .. " ms") end
	return now
end
local rendered_key, rendered_at = nil, -math.huge
-- Unchanged cards keep their node across renders; 256 covers a big session's cards and tabs.
local subtree_cache = render_cache.new(256)
local isolation_from_path
local workspace_recency=require("./workspace_recency")
local vibe=require("./vibe")
-- Vibe workers live only in tool results the transcript API strips, so the session file is tailed:
-- one read per pane in flight at a time, at most every 4 s; the last result is kept meanwhile.
local vibe_state = {}
local function read_vibe(pane, file)
	local st = vibe_state[pane]
	st.busy, st.at = true, tern.now()
	local ok = pcall(tern.process.run, vibe.command(file), {timeout_ms = 4000}, function(result)
		st.busy, st.messages = false, vibe.messages(result.stdout, tern.json.decode)
		if activity[pane] then activity[pane].dirty = true end
	end)
	if not ok then st.busy = false end
end

local workspace_order_mod=require("./workspace_order")
local workspace_stamps=tern.kv.get("workspace_recency") or {}
local workspace_order=tern.kv.get("workspace_order") or {}
local workspace_lift, workspace_view
local workspace_tab_counts={}
local stamped_session
local closing_native_tabs={}
-- Last time each agent was seen working, waiting or focused (wall-clock ms, kv `agent_last_active`); idle auto-close reads it.
ext.last_active=tern.kv.get("agent_last_active") or {}
local focused_by_tab = {}
local sidebar_share = tonumber(tern.kv.get("native_sidebar_share")) or 0.20
local workspace_expanded = tern.kv.get("workspace_expanded") or {}
local subagents_expanded = tern.kv.get("subagents_expanded") or {}
local shortcuts = tern.kv.get("shortcuts") or {}
local sidebar_settings = tern.kv.get("sidebar_settings") or {}
local fullscreen_state = {value = nil, busy = false}
probe_fullscreen = function(cx, force)
	if tern.runtime.os ~= "macos" or fullscreen_state.busy then return end
	fullscreen_state.busy = true
	tern.process.run({"/usr/bin/osascript","-e",[[tell application "System Events" to tell process "Tern" to get value of attribute "AXFullScreen" of (first window whose value of attribute "AXMain" is true)]]},{timeout_ms=2500},function(res,nextCx)
		fullscreen_state.busy = false
		if not res or res.status ~= 0 then return end
		local full = string.lower((res.stdout or ""):match("%a+") or "") == "true"
		if fullscreen_state.value ~= full then
			fullscreen_state.value = full
			refresh(nextCx or cx)
		end
	end)
end
poll_fullscreen = function(cx)
	probe_fullscreen(cx)
	tern.timer(4000, function(later) if later then poll_fullscreen(later) end end)
end
tern.timer(0, function(cx) if cx then poll_fullscreen(cx) end end)

-- Harnesses running in terminal panes (see terminal_agents.luau), keyed by pane id.
local terminal_panes = {}
local terminal_scan = {at = -math.huge, busy = false}
local terminal_records = {}
local terminal_reads = {}
local remote_keys = {}
ext.remote_probes = {}
ext.host_info = require("./hosts")
local terminal_notices = {}

local acp_detect_cache = {}
-- `panes` is the caller's one `cx.session:panes()` result: a pane lookup per agent is a native call,
-- and dozens of those in one timer callback stack into a budget pause.
local function agent_infos(cx, panes)
	local infos=cx.agents:list()
	local now=tern.now()
	local focused=cx.session:focused()
	local pane_by_id={}
	for _,pane in panes or {} do pane_by_id[pane.pane]=pane end
	for _,info in infos do
		local pane=pane_by_id[info.pane]
		local acp=terminal_agents.acp_key(info, pane)
		if acp then
			info.harness_key=acp
			if not info.model or info.model=="" then info.model=terminal_agents.label(acp) end
		end
		local raw=info.state
		-- A moved or just-resumed agent pane can still carry the previous
		-- session's "working" state. The pane's own busy flag is current.
		local pane=pane_by_id[info.pane]
		if raw=="working" and pane and pane.busy==false then raw="idle" end
		if raw=="idle" or raw=="exited" or raw=="waiting_input" then completed_signals[info.pane]=nil end
		local reported=completed_signals[info.pane] or raw
		if (raw=="working" or completed_signals[info.pane]) and info.pane==focused then
			local cached=status_reads[info.pane]
			if not cached or cached.raw~=raw or now-cached.at>=15000 then
				local ok,tree=pcall(function()return cx.session:view(info.pane,{nodes=512})end)
				local state,source=agent_state.reconcile(reported,if ok then tree else nil,nil)
				cached={raw=raw,state=state,source=source,at=now}
				status_reads[info.pane]=cached
			end
			if cached.source=="view" and cached.state=="working" then completed_signals[info.pane]=nil end
			info.state=cached.state
		else info.state=reported end
	end
	-- ACP chats launched by typing `agy` inside a shell run `tern acp` inside zsh, so
	-- cx.agents:list reports program="zsh", command=nil. Identify them by surface.id == "acp".
	for _, info in infos do
		if not info.synthetic and not info.harness_key and not info.omp_session_file then
			local cached = acp_detect_cache[info.pane]
			if cached and now - cached.at < 60000 then
				info.harness_key = cached.key
			else
				local ok, root = pcall(function() return cx.session:surface(info.pane, {root="main", depth=4, nodes=400}) end)
				local key = ok and terminal_agents.acp_surface_key(root, info) or nil
				if key then info.harness_key = key end
				acp_detect_cache[info.pane] = {at = now, key = key}
			end
			if info.harness_key and (not info.model or info.model == "") then
				info.model = terminal_agents.label(info.harness_key)
			end
		end
	end
	return infos
end

local function sample(cx, infos, read)
	local now = tern.now()
	local wall = os.time()*1000
	local seen = {}
	local focused = cx.session:focused()
	local changed=false
	local content=false
	local fresh_count=0
	-- Another window may have ordered panes since this one last read.
	recency=tern.kv.get("agent_recency") or recency
	for _, info in infos do
		seen[info.pane] = true
		local record = activity[info.pane]
		local fresh = not record
		if fresh then
			record = {state=info.state, read_at=-math.huge, dirty=true, updated_at=now, activity_bump_at=now, snapshot={steps={}},subagents=subagents.clean(subagent_rows[string.format("%.0f",info.pane)] or {},wall)}
			activity[info.pane] = record
			fresh_count+=1
			content = true
			local key=string.format("%.0f",info.pane)
			record.recent_order=recency.panes[key]
			if not record.recent_order then
				recency.next+=1
				recency.panes[key]=recency.next
				record.recent_order=recency.next
				changed=true
			end
		end
		if record.state ~= info.state then
			-- A real transition (working, waiting, finished) moves the row up; first
			-- sight already ordered it and transcript polls never bump. Focusing can
			-- flip a pane's state through the focused native-view reconcile, so never
			-- reorder on the pane that just gained or lost focus.
			content = true
			if not fresh and not (focused == info.pane or record.was_focused) then
				recency.next+=1
				local key=string.format("%.0f",info.pane)
				recency.panes[key]=recency.next
				record.recent_order=recency.next
				changed=true
			end
			record.dirty = true
			record.updated_at = now
			if record.state == "working" and info.state == "idle" then record.unseen = focused ~= info.pane; record.finished_at=now end
			if info.state == "working" then record.unseen=false; record.finished_at=nil; record.progress_completed_at=nil end
			if info.synthetic and info.state == "waiting_input" then table.insert(terminal_notices, {pane=info.pane, reason="Needs your input"}) end
			if info.synthetic and record.state == "working" and info.state == "idle" then table.insert(terminal_notices, {pane=info.pane, reason="Finished"}) end
		end
		if focused == info.pane then
			record.unseen = false
		end
		record.last_seen = now
		record.state = info.state
		record.was_focused = focused == info.pane
		if info.harness_key ~= record.harness_key then record.harness_key = info.harness_key; record.dirty = true; content = true end
		if info.synthetic then record.read_at, record.dirty, record.synthetic = now, false, true end
	end
	for pane in activity do
		if not seen[pane] and now-(activity[pane].last_seen or now)>30000 then activity[pane]=nil; recency.panes[string.format("%.0f",pane)]=nil; changed=true end
	end
	for _, info in infos do if not info.harness_key and activity[info.pane] then activity[info.pane].harness_key = nil end end
	for pane in vibe_state do if not activity[pane] then vibe_state[pane] = nil end end
	if changed then tern.kv.set("agent_recency",recency) end
	if content then refresh_due = true end
	if not read then return fresh_count end
	-- ACP chats (`tern acp <harness>`) draw TSP chat surfaces rather than an omp transcript.
	-- Read one ACP surface per tick into progress.sample's message format; OMP's own path is unchanged.
	local acp_pick, acp_due
	for pane, record in activity do
		if record.harness_key and (record.state ~= "exited" or record.read_at == -math.huge) then
			local due = if record.read_at == -math.huge then -math.huge elseif record.dirty then record.read_at
				else record.read_at + (if record.state == "working" or record.state == "waiting_input" then 3000 else 15000)
			if due <= now and (not acp_due or due < acp_due) then acp_pick, acp_due = pane, due end
		end
	end
	if acp_pick then
		local record = activity[acp_pick]
		local first_read = record.read_at == -math.huge
		terminal_scan.step = "acp surface read"
		local ok, root = pcall(function() return cx.session:surface(acp_pick, {root="main", depth=8, nodes=5000}) end)
		if ok and (type(root) ~= "table" or not root.main) then
			local rok, res = pcall(function() return cx.session:read(acp_pick, {as="table", lines=80, scrollback=true, max_chars=32000}) end)
			if rok and type(res) == "table" and type(res.surface) == "table" then root = res.surface else root = nil end
		end
		local snapshot
		if ok and type(root) == "table" then
			local messages, todo_override = terminal_agents.surface_messages(root)
			record.empty_transcript = false
			snapshot = progress.sample(messages, record.snapshot, record.state, nil, todo_override)
			record.unavailable = false
		else
			snapshot = record.snapshot or {steps = {}}
			record.unavailable = true
		end
		local snapshot_changed = not first_read and tern.json.encode(snapshot) ~= tern.json.encode(record.snapshot)
		record.snapshot = snapshot
		local todo = snapshot.todo
		if todo and todo.done == todo.total and record.state == "idle" then record.progress_completed_at = record.progress_completed_at or now
		else record.progress_completed_at = nil end
		if snapshot_changed then
			record.updated_at = now
			if record.state == "working" and acp_pick ~= focused and not record.was_focused
				and now - (record.activity_bump_at or -math.huge) >= 60000 then
				recency.next += 1
				recency.panes[string.format("%.0f", acp_pick)] = recency.next
				record.recent_order = recency.next
				record.activity_bump_at = now
				tern.kv.set("agent_recency", recency)
			end
		end
		record.read_at, record.dirty = now, false
		if first_read or snapshot_changed then content = true end
	end
	local pick=progress.next_read(activity,now,focused)
	-- ACP records already read above must not also go down the OMP transcript reader.
	if pick and activity[pick] and activity[pick].harness_key then pick = nil end
	if pick then
		local record = activity[pick]
		-- The loading label disappears on the first read even when the snapshot stays empty.
		local first_read = record.read_at == -math.huge
		local was_unavailable, was_empty = record.unavailable, record.empty_transcript
		-- The transcript window is short; a missing todo gets one deeper look now and then, so a list whose
		-- tool call scrolled out of the window still shows (progress.sample then carries it forward).
		-- A 400-message read is the plugin's largest allocation, so after the first look only a pane the
		-- user is watching keeps paying for it; an idle pane is already carried by its last snapshot.
		local deep = not record.snapshot.todo and
			(record.read_at == -math.huge or (now-(record.deep_read_at or -math.huge)>=60000
				and (record.state=="working" or #(record.subagents or {})>0 or pick==focused)))
		if deep then record.deep_read_at = now end
		terminal_scan.step = "transcript read"
		local ok, messages = pcall(function()
			return cx.agents:transcript(pick, {last=if deep then 200 else 60})
		end)
		if ok then
			local session = pane_sessions[tostring(pick)]
			if vibe.used(messages) and session and session.file then
				local st = vibe_state[pick] or {at = -math.huge, busy = false, messages = {}}
				vibe_state[pick] = st
				for _, message in st.messages do table.insert(messages, message) end
				if not st.busy and now - st.at >= 4000 then read_vibe(pick, session.file) end
			end
			terminal_scan.step = "subagent scan"
			local children=subagents.clean(subagents.scan(messages,record.subagents,now,wall),wall)
			terminal_scan.step = "subagent encode"
			if tern.json.encode(children)~=tern.json.encode(record.subagents) then
			 subagent_rows[string.format("%.0f",pick)]=children
			 tern.kv.set("subagent_rows",subagent_rows)
			 content = true
			end
			record.subagents=children
			record.empty_transcript=type(messages)~="table" or #messages==0
			-- An empty transcript is not idle evidence: a terminal omp session can return {} while it runs.
			local native_view
			if pick==focused and record.read_at ~= -math.huge
				and (record.dirty or not record.snapshot.todo or record.snapshot.todo.done<record.snapshot.todo.total) then
				terminal_scan.step = "native view"
				local view_ok,tree=pcall(function() return cx.session:view(pick,{nodes=256}) end)
				if view_ok then native_view=tree end
			end
			terminal_scan.step = "progress sample"
			local snapshot=progress.sample(messages,record.snapshot,record.state,native_view)
			terminal_scan.step = "snapshot encode"
			local snapshot_changed = record.read_at ~= -math.huge and tern.json.encode(snapshot) ~= tern.json.encode(record.snapshot)
			if #record.subagents > 0 then
				-- Once the parent is idle, keep the finished batch's todo and steps as
				-- history: a later prompt clears the live snapshot, not the batch card.
				if snapshot.todo then record.history_todo=snapshot.todo end
				if #snapshot.steps > 0 then record.history_steps=snapshot.steps end
				if record.state=="idle" then
					if not snapshot.todo and record.history_todo then snapshot.todo=record.history_todo end
					if #snapshot.steps==0 and record.history_steps then snapshot.steps=record.history_steps end
				end
			end
			if snapshot_changed then
				record.updated_at=now
				content = true
			end
			-- Live work climbs the list at most every minute: rows should not jump around
			-- while the user reads. The focused row never moves under the pointer.
			if snapshot_changed and record.state=="working" and pick~=focused and not record.was_focused
				and now-(record.activity_bump_at or -math.huge)>=60000 then
				recency.next+=1
				local key=string.format("%.0f",pick)
				recency.panes[key]=recency.next
				record.recent_order=recency.next
				record.activity_bump_at=now
				tern.kv.set("agent_recency",recency)
			end
			record.snapshot = snapshot
			local todo=snapshot.todo
			if todo and todo.done==todo.total and record.state=="idle" then record.progress_completed_at=record.progress_completed_at or now
			else record.progress_completed_at=nil end
		end
		record.unavailable = not ok
		record.read_at, record.dirty = now, false
		if first_read or was_unavailable ~= record.unavailable or was_empty ~= record.empty_transcript then content = true end
	end
	if content then refresh_due = true end
	return fresh_count
end

-- Host listing, reused for a second while the current host stays the same. Host switches invalidate it.
local hosts_cache, hosts_cache_at, hosts_cache_current = {}, -math.huge, nil
local function hosts_list(cx)
	local current = cx.hosts:current().id
	local now = tern.now()
	if current ~= hosts_cache_current or now - hosts_cache_at >= 1000 then
		hosts_cache, hosts_cache_at, hosts_cache_current = cx.hosts:list(), now, current
	end
	return hosts_cache
end

-- Owning host of a pane ("panes") or session ("sessions"); nil when unknown.
local function host_of(cx,field,id)
	for _, host in hosts_list(cx) do
		for _, item in host[field] or {} do if item == id then return host end end
	end
	return nil
end

-- Makes `host` current before an action that would otherwise run on the wrong host.
-- Returns false (after a toast) when the host is not connected.
local function use_host(cx,host)
	if not host then return true end
	if not ext.host_info.reachable(host) then cx:toast("info","Host unavailable",host.name .. " · " .. ext.host_info.reason(host)); return false end
	if host.id ~= cx.hosts:current().id then cx.hosts:switch(host.id) end
	return true
end

-- Remote tabs run `omp` through their host's shell; local tabs need the resolved binary.
local function omp_cmd(host)
	if host and host.kind == "remote" then return "omp" end
	return executables.omp_bin()
end

-- Omp agents plus harnesses found in terminal panes. Terminal rows take their state from
-- screen reads, so they never reach the omp transcript path.
local function all_infos(cx)
	local panes = cx.session:panes()
	local infos = agent_infos(cx, panes)
	local omp = {}
	for _, info in infos do omp[info.pane] = true end
	local next_remote, live, next_probes = {}, {}, {}
	local probes_left = 1
	local host_of_pane = {}
	for _, host in hosts_list(cx) do
		for _, id in host.panes or {} do host_of_pane[id] = host_of_pane[id] or host end
	end
	for _, pane in panes do
		if pane.kind == "terminal" and not omp[pane.pane] and not owned[pane.pane] then
			local host = host_of_pane[pane.pane]
			local key
			if host and host.kind == "remote" then
				key = terminal_agents.classify_title(pane.title, pane.running and pane.running.line)
				if not key and not pane.at_prompt then key = remote_keys[pane.pane] end
				-- No title evidence: read the screen for a harness banner. One pane per call, each
				-- at most every 30 s, and only while its host answers.
				next_probes[pane.pane] = ext.remote_probes[pane.pane]
				if not key and not pane.at_prompt and probes_left > 0 and ext.host_info.reachable(host)
					and tern.now() - (ext.remote_probes[pane.pane] or -math.huge) >= 30000 then
					probes_left -= 1
					next_probes[pane.pane] = tern.now()
					local ok, text = pcall(function() return cx.session:read(pane.pane, {as="text", lines=25, scrollback=false}) end)
					if ok then key = terminal_agents.classify_screen(text) end
				end
				next_remote[pane.pane] = key
			else
				key = terminal_panes[pane.pane]
			end
			if key then
				live[pane.pane] = true
				table.insert(infos, {pane=pane.pane, state=(terminal_records[pane.pane] or {}).state or "idle", cwd=pane.cwd,
					title=terminal_agents.clean_title(pane.title, key, pane.cwd), model=terminal_agents.label(key), command=key, synthetic=true})
			end
		end
	end
	remote_keys, ext.remote_probes = next_remote, next_probes
	for pane in terminal_records do
		if not live[pane] then terminal_records[pane] = nil; terminal_reads[pane] = nil end
	end
	return infos
end

-- At most two screen reads per activity tick: the focused harness, then the least recently read.
local function read_terminal_screens(cx, infos)
	local now = tern.now()
	local focused = cx.session:focused()
	local due = {}
	for _, info in infos do
		if info.synthetic then table.insert(due, info) end
	end
	local function last_read(info)
		if info.pane == focused then return -math.huge end
		return terminal_reads[info.pane] or -math.huge
	end
	table.sort(due, function(a, b) return last_read(a) < last_read(b) end)
	for i = 1, math.min(2, #due) do
		local info = due[i]
		terminal_reads[info.pane] = now
		local ok, text = pcall(function() return cx.session:read(info.pane, {as="text", lines=25, scrollback=false}) end)
		if ok and type(text) == "string" then
			local record = terminal_agents.state(terminal_records[info.pane], text, now)
			terminal_records[info.pane] = record
			info.state = record.state
		end
	end
end

-- One process scan per 4 s finds harnesses in local panes (see terminal_agents.SCAN).
local function scan_terminals()
	local now = tern.now()
	if terminal_scan.busy or now - terminal_scan.at < 10000 then return end
	terminal_scan.at = now
	terminal_scan.busy = true
	local ok = pcall(tern.process.run, {"/bin/sh", "-c", terminal_agents.SCAN}, {timeout_ms = 5000}, function(result)
		terminal_scan.busy = false
		if result and result.status == 0 then terminal_panes = terminal_agents.parse_scan(result.stdout) end
	end)
	if not ok then terminal_scan.busy = false end
end

-- Local-only checkout/worktree classification for agent cards. One ovnfs and
-- one omp scan per 30 s; git checkout detection is cached per cwd.
local ISOLATION_TTL = 300000
local isolation_scan = {at = -math.huge, checkouts = {}, worktrees = {}, busy = false}
local isolation_git = {}

local function decode_json(text)
	local ok, value = pcall(tern.json.decode, text)
	return if ok then value else nil
end

local function scan_isolation(cx)
	if isolation_scan.busy or tern.now() - isolation_scan.at < ISOLATION_TTL then return end
	isolation_scan.busy = true
	local pending = 2
	local function finish()
		pending -= 1
		if pending == 0 then
			isolation_scan.at = tern.now()
			isolation_scan.busy = false
		end
	end
	local checkouts = pcall(tern.process.run, {ovnfs_bin(), "ls", "--json"}, {timeout_ms = 5000}, function(result)
		isolation_scan.checkouts = {}
		local data = decode_json(result.stdout)
		if result.status == 0 and type(data) == "table" and type(data.checkouts) == "table" then
			for _, co in data.checkouts do
				if type(co) == "table" and type(co.path) == "string" then
					isolation_scan.checkouts[#isolation_scan.checkouts + 1] = {
						path = co.path, name = co.name or paths.basename(co.path) or co.path,
						source = tostring(co.source or ""), dirty = co.dirty == true,
					}
				end
			end
		end
		finish()
	end)
	if not checkouts then finish() end
	local managed = pcall(tern.process.run, {executables.omp_bin(), "worktree", "list", "--json"}, {timeout_ms = 5000}, function(result)
		isolation_scan.worktrees = {}
		local data = decode_json(result.stdout)
		local list = if type(data) == "table" then (if type(data.worktrees) == "table" then data.worktrees else data) else nil
		if result.status == 0 and type(list) == "table" then
			for _, wt in list do
				if type(wt) == "table" and type(wt.path) == "string" then
					isolation_scan.worktrees[#isolation_scan.worktrees + 1] = {
						path = wt.path, name = wt.label or paths.basename(wt.path) or wt.path,
						detail = wt.branch or wt.state or "worktree",
					}
				end
			end
		end
		finish()
	end)
	if not managed then finish() end
end

local function git_isolation(cx, cwd)
	local now = tern.now()
	local entry = isolation_git[cwd]
	if entry and now - entry.at < ISOLATION_TTL then return entry end
	if entry and entry.pending then return entry end
	entry = {at = now, pending = true}
	isolation_git[cwd] = entry
	local ok = pcall(tern.process.run, {
		"/usr/bin/git", "-C", cwd, "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir", "--abbrev-ref", "HEAD",
	}, {timeout_ms = 5000}, function(result)
		entry.pending = nil
		entry.at = tern.now()
		if result.status == 0 then
			local git_dir, common, branch = string.match(result.stdout, "^([^\n]*)\n([^\n]*)\n([^\n]*)")
			if git_dir and common and git_dir ~= common then
				entry.worktree = true
				entry.branch = if branch and branch ~= "HEAD" then branch else nil
			end
		end
	end)
	if not ok then entry.pending = nil end
	return entry
end

isolation_from_path = function(path)
	if type(path) ~= "string" or path == "" then return nil end
	local best_checkout = nil
	for _, item in isolation_scan.checkouts do
		if paths.under(item.path, path) and (not best_checkout or #item.path > #best_checkout.path) then best_checkout = item end
	end
	if best_checkout then
		return {
			kind = "co", name = best_checkout.name,
			detail = (if best_checkout.dirty then "dirty" else "clean") .. " · " .. best_checkout.source,
			dirty = best_checkout.dirty,
		}
	end
	local best_tree = nil
	for _, item in isolation_scan.worktrees do
		if paths.under(item.path, path) and (not best_tree or #item.path > #best_tree.path) then best_tree = item end
	end
	if best_tree then return {kind = "wt", name = best_tree.name, detail = best_tree.detail} end
	return nil
end

local function isolation_for(cx, cwd)
	if type(cwd) ~= "string" or cwd == "" then return nil end
	scan_isolation(cx)
	local known = isolation_from_path(cwd)
	if known then return known end
	local git = git_isolation(cx, cwd)
	if git and git.worktree then
		return {kind = "wt", name = paths.basename(cwd) or cwd, detail = git.branch or "worktree"}
	end
	return nil
end

local session_isolation = {}
local session_scan_busy = false
local function isolation_from_session(cx, file)
	if type(file) ~= "string" or file == "" then return nil end
	local now = tern.now()
	local entry = session_isolation[file]
	if entry and now - entry.at < ISOLATION_TTL then return entry.iso end
	if entry and entry.pending then return entry.iso end
	scan_isolation(cx)
	if not next(isolation_scan.checkouts) and not next(isolation_scan.worktrees) then
		return entry and entry.iso
	end
	if session_scan_busy then return entry and entry.iso end
	session_scan_busy = true
	entry = {at = now, pending = true, iso = entry and entry.iso}
	session_isolation[file] = entry
	local ok = pcall(tern.process.run, {"/usr/bin/tail", "-n", "120", file}, {timeout_ms = 5000}, function(result)
		entry.pending = nil
		entry.at = tern.now()
		session_scan_busy = false
		if result.status == 0 then
			local lines = {}
			for line in string.gmatch(result.stdout, "[^\n]+") do lines[#lines + 1] = line end
			-- The newest explicit path wins: a later `cd` or file read outside
			-- the checkout removes the badge instead of preserving old history.
			for i = #lines, 1, -1 do
				local decoded, value = pcall(tern.json.decode, lines[i])
				if decoded and type(value) == "table" and value.customType == "tool_execution_start" then
					local data = value.data
					local args = if type(data) == "table" then data.args else nil
					local candidate = nil
					if type(args) == "table" and type(args.path) == "string" and args.path ~= "" then
						candidate = args.path
					end
					-- A command that starts with `cd <absolute dir>` moves the working dir;
					-- shortcut: only the leading cd is read, later `cd`s in one command are not.
					if not candidate and type(args) == "table" and type(args.command) == "string" then
						local target = string.match(args.command, "^%s*cd%s+['\"]?([^%s;&|'\"]*)")
						if target and paths.is_absolute(target) then candidate = target end
					end
					if not candidate and type(data) == "table" and type(data.cwd) == "string" and data.cwd ~= "" then candidate = data.cwd end
					if candidate then
						candidate = string.gsub(candidate, "^['\"]", "")
						candidate = string.gsub(candidate, "['\"]$", "")
						entry.iso = isolation_from_path(candidate)
						-- `cd /tmp && ovnfs explain <checkout>` still works on the checkout.
						if not entry.iso and type(args) == "table" and type(args.command) == "string" then
							for _, item in isolation_scan.checkouts do
								if string.find(args.command, item.path, 1, true) then entry.iso = isolation_from_path(item.path); break end
							end
						end
						break
					end
				end
			end
		end
	end)
	if not ok then
		entry.pending = nil
		session_scan_busy = false
	end
	return entry.iso
end

local block_ready

local booted=false

local function discover(cx)
 owned,pending={},{}
 if not booted then
  booted=true
  -- A block from the previous plugin VM may look alive but exits with "no block
  -- type": close this host's blocks once so the current VM opens a fresh one.
  -- Canvases are adopted (the lease arbitrates them) and remote blocks are left
  -- to the exit/missing-block checks below, so windows never tear each other down.
  for _,pane in cx.session:panes() do
   if pane.block=="switchboard.sidebar" then
    local host=host_of(cx,"panes",pane.pane)
    if not host or host.kind~="remote" then pcall(cx.layout.close,pane.pane) end
   end
  end
 end
 local canvases=cx.canvas:list()
 local mine,tabs={},{}
 for _,c in canvases do
  if c.owner==PLUGIN_ID and cx.session:pane(c.pane) then
   local tab=cx.session:tab_of(c.pane)
   if tab then tabs[c.pane]=tab; table.insert(mine,c.pane) end
  end
 end
 local canvas_keeper=placement.owner.keepers(mine,tabs)
 for _,c in canvases do
  if c.owner==PLUGIN_ID and cx.session:pane(c.pane) then
   local pane=c.pane
   local tab=tabs[pane]
   if tab and canvas_keeper[tab]==pane then
    known_agent_tabs[pane]=nil
    if not is_canvas[pane] then
      forget_pane(pane)
    end
    owned[pane]=true
    is_canvas[pane]=true
    pending[tab]=pane
   else
    owned[pane]=nil
    is_canvas[pane]=nil
    forget_pane(pane)
    pcall(cx.layout.close,pane)
   end
  end
 end
 for _,pane in cx.session:panes() do
  if pane.block=="switchboard.sidebar" then
   local host=host_of(cx,"panes",pane.pane)
   local missing_block = pane.error and string.find(pane.error, "no block type", 1, true)
   local close_block = pane.exited or missing_block
   if not close_block and host and host.kind=="remote" then
    close_block = not host.current or not block_ready(cx,"switchboard.sidebar")
   elseif not close_block and (not host or host.current) then
    close_block = not block_ready(cx,"switchboard.sidebar")
   end
   if close_block then
    -- A block host from before a plugin rename exits with "no block type"; a
    -- remote host without the plugin must use the local canvas instead.
     forget_pane(pane.pane)
     is_canvas[pane.pane]=nil
    cx.layout:close(pane.pane)
   else
    local tab=pane.tab or cx.session:tab_of(pane.pane)
    if tab and pending[tab] then
      forget_pane(pane.pane)
     cx.layout:close(pane.pane)
    else
     owned[pane.pane]=true
     is_canvas[pane.pane]=nil
     if tab then pending[tab]=pane.pane end
    end
   end
  end
 end
 for pane in is_canvas do if not owned[pane] then is_canvas[pane]=nil end end
 -- Keep a just-created sidebar until the host lists it; otherwise the next
 -- poll forgets it and opens a duplicate with an empty view.
 for tab,entry in creating do
  if tern.now()-entry.at < 5000 then
   if not pending[tab] then pending[tab]=entry.pane end
   owned[entry.pane]=true
   if entry.canvas then is_canvas[entry.pane]=true end
  end
 end
end

local warned_block_hosts={}

block_ready=function(cx,kind)
 for _,block in cx.session:block_types() do if block.kind==kind then return true end end
 return false
end

local function hint_missing_host(cx,kind,title)
 local host=cx.hosts:current()
 if warned_block_hosts[host.id .. ":" .. kind] then return end
 warned_block_hosts[host.id .. ":" .. kind]=true
 cx:toast("info",title, "Switchboard could not draw its local sidebar here. Switch back with Switchboard: local host.")
end

-- Tern resizes in whole terminal cells (about 0.0055 of the window) and measures a hidden tab in other
-- cell metrics, so shares closer than this are the same width. A tighter test re-resized tabs on every
-- visit, and reading the tab just left (now hidden) mistook the metric difference for a dragged divider
-- and pushed it to every tab.
ext.tolerance=0.007
ext.min_share=0.12
-- ⌘B hides the sidebar by closing its panes (Tern keeps a pane at least 10% wide); the user's width stays in
-- sidebar_share and the next ⌘B brings the panes back.
ext.collapsed=tern.kv.get("sidebar_collapsed")==true
ext.saved_share=tonumber(tern.kv.get("native_sidebar_share"))
-- A moved divider is the user's: keep it for every tab. Logged so a width that drifts on its own can be traced.
ext.drag={}
ext.commit_width=function(cx,tab,pane,width)
 tern.log.warn(string.format("switchboard: sidebar width %.4f -> %.4f (divider moved)",sidebar_share,width))
 sidebar_share=math.clamp(width,ext.min_share,0.6)
 tern.kv.set("native_sidebar_share",sidebar_share)
 ext.saved_share=sidebar_share
 applied_share[pane]=sidebar_share
 width_seen[pane]=width
 ext.drag={}
 -- A divider dragged past the minimum snaps back so every tab shows the same width.
 if math.abs(width-sidebar_share)>ext.tolerance then
  pcall(placement.size,cx,tab,pane,sidebar_share,if sidebar_settings.right_side==true then "right" else "left")
  local shape=cx.session:layout(tab)
  width_seen[pane]=shape and placement.share(shape.root,pane) or sidebar_share
 end
end
-- Sampled while the focused tab is on screen, from the poll. A change counts once two samples agree, so a
-- drag in progress is not saved at every step.
ext.sample_width=function(cx)
 local focus=cx.session:focused()
 local tab=focus and cx.session:tab_of(focus)
 local pane=tab and pending[tab]
 if ext.collapsed or not pane or pane~=active_sidebar or not width_seen[pane] then return end
 local shape=cx.session:layout(tab)
 local width=shape and placement.share(shape.root,pane)
 if not width then return end
 local action,candidate=placement.drag_step(ext.drag,pane,tab,width,width_seen[pane],ext.tolerance)
 if action=="commit" then ext.commit_width(cx,tab,pane,width) else ext.drag=candidate or {} end
end
local function place(cx,target,prewarm)
 if ext.collapsed then return end
 local tab=target and cx.session:tab_of(target)
 if not tab then return end
 local side=if sidebar_settings.right_side==true then "right" else "left"
 -- Never read the tab just left: it is hidden now. A change sampled while it was on screen is kept.
 local seen=ext.drag
 if not prewarm and seen.pane and seen.pane==active_sidebar and cx.session:tab_of(seen.pane)~=tab then
  if cx.session:pane(seen.pane) then ext.commit_width(cx,seen.tab,seen.pane,seen.width) end
  ext.drag={}
 end
 local pane=pending[tab]
 local shape=cx.session:layout(tab)
 if not shape then return end
 -- A freshly opened canvas or block can take a poll to appear in panes/canvas
 -- lists. Without this guard every refresh opened another sidebar.
 local guard=creating[tab]
 if guard then
  if cx.session:pane(guard.pane) and owned[guard.pane] then creating[tab]=nil
  elseif tern.now()-guard.at<5000 then return
  else creating[tab]=nil end
 end
 if not pane then
  local has_block=block_ready(cx,"switchboard.sidebar")
  local host=host_of(cx,"panes",target)
  -- Remote hosts and hosts without the plugin get the local window-half UI.
  local use_canvas=(host and host.kind=="remote") or not has_block
  if use_canvas then
   local ok,cane=pcall(function()
    return cx.canvas:open({title="Switchboard",view=tern.ui.col({}),how="beside",target=placement.first(shape.root),dir=side,ratio=sidebar_share,focus=false})
   end)
   if ok and cane then
    force_until=tern.now()+3000
    pane=cane
    owned[pane],pending[tab]=true,pane
    is_canvas[pane]=true
    creating[tab]={pane=pane,at=tern.now(),canvas=true}
    shape=cx.session:layout(tab)
   end
  end
  if not pane then
   if not has_block then
    hint_missing_host(cx,"switchboard.sidebar","Switchboard is not installed on this host")
    return
   end
   pane=cx:new_block("switchboard.sidebar",{sidebar_snapshot or ""},nil,{target=placement.first(shape.root),dir=side,ratio=sidebar_share,focus=false})
   if not pane then error("Cannot open Switchboard sidebar block") end
   force_until=tern.now()+3000
   owned[pane],pending[tab]=true,pane
   is_canvas[pane]=nil
   creating[tab]={pane=pane,at=tern.now(),canvas=false}
   shape=cx.session:layout(tab)
  end
 end
 local info=cx.session:pane(pane)
 if info.floating then cx.layout:dock(pane,target,side,{focus=false}); shape=cx.session:layout(tab) end
local root=shape.root
local share=sidebar_share
local on_side=root.split=="right" and ((side=="left" and root[1] and root[1].pane==pane)
 or (side=="right" and root[2] and root[2].pane==pane))
if on_side then
 -- A stable visited tab never retunes itself on a status/title poll. Only
 -- a newly visited tab or a changed user width needs native ratio correction.
 if not applied_share[pane] or math.abs(applied_share[pane]-share)>ext.tolerance
  or (pane~=active_sidebar and math.abs(placement.share(root,pane)-share)>ext.tolerance) then
  local before=placement.share(root,pane)
  placement.size(cx,tab,pane,share,side)
  local after=placement.share(cx.session:layout(tab).root,pane)
  tern.log.warn(string.format("switchboard: sidebar resize tab %s pane %s: %.4f -> %.4f (want %.4f, active=%s)",tostring(tab),tostring(pane),before or -1,after or -1,share,tostring(pane==active_sidebar)))
  applied_share[pane]=share
 end
else
 local clean=model.clean_layout(shape.root,{[pane]=true})
 if clean then
  placement.wrap(cx,tab,pane,clean,share,side)
  placement.size(cx,tab,pane,share,side)
 end
 applied_share[pane]=share
  if not prewarm then cx.layout:focus(target) end
 end
 active_sidebar=pane
 local current=cx.session:layout(tab)
 width_seen[pane]=placement.share(current.root,pane)
if ext.saved_share~=sidebar_share then ext.saved_share=sidebar_share; tern.kv.set("native_sidebar_share",sidebar_share) end
end

local function mark_quotas_stale()
	quota_state=if #quotas>0 then "Limits may be stale · click to retry" else "Limits unavailable"
	for _,row in quotas do row.stale=true end
end

local function read_usage(cx, force)
	local now=tern.now()
	if quota_busy then
		if now-(quota_started_at or now)<65000 then return end
		quota_generation+=1
		quota_busy=false
		quota_started_at=nil
		quota_at=now
		mark_quotas_stale()
		return
	end
	local wall=quota_epoch and (quota_epoch+now-quota_epoch_at)
	local reset_due=wall and usage.reset_due(quotas,wall)
	if not force and now-quota_at < (if reset_due then 30000 else 60000) then return end
	quota_busy,quota_at=true,now
	quota_started_at=now
	quota_generation+=1
	local generation=quota_generation
	-- Same binary agents launch with: OMP_BIN, then the usual install paths, then PATH.
	-- Tern's managed omp is one of those; a hardcoded managed path missed installs Tern
	-- does not manage and made every quota read fail locally.
	local executable=executables.omp_bin()
	local function current() return quota_busy and generation==quota_generation end
	local function fail()
		if not current() then return end
		quota_busy=false
		quota_started_at=nil
		mark_quotas_stale()
	end
	local function fetch()
		tern.process.run({executable,"usage","--json","--redact"},{timeout_ms=45000},function(result)
			if not current() then return end
			local parsed,value=pcall(tern.json.decode,result.stdout)
			if result.status==0 and parsed and type(value)=="table" and type(value.reports)=="table" then
				local generated_at=if type(value.generatedAt)=="number" then value.generatedAt else wall
				local scanned,rows=pcall(usage.scan,value,generated_at)
				if not scanned then fail(); return end
				quotas=rows
				if generated_at then quota_epoch,quota_epoch_at=generated_at,tern.now() end
				quota_state=if #quotas==0 then "No reported limits" else nil
				for _,row in quotas do if row.stale then quota_state="Refreshing old limits…"; break end end
				quota_busy=false
				quota_started_at=nil
			else fail() end
		end)
	end
	local ok=pcall(function()
		if reset_due then
			-- Only a reset may clear OMP's cached reports; a manual refresh must not
			-- erase a provider that is not currently reporting.
			tern.process.run({executable,"usage","invalidate"},{timeout_ms=15000},function(result)
				if not current() then return end
				if result.status==0 then
					local started=pcall(fetch)
					if not started then fail() end
				else fail() end
			end)
		else fetch() end
	end)
	if not ok then fail() end
end


-- Tern pane ids are ephemeral, so ask inspect for each live agent's omp session
-- only while a pane is unmapped, its cwd moved, its title changed (OMP /new
-- swaps the session in place), or the mapping is older than 30 s. A pane that
-- reports no session is remembered per title/cwd so a shell at a reused pane id
-- never triggers an inspect every refresh.
local session_misses={}
local function refresh_sessions(cx, agents, titles)
	if session_busy then return end
	local now=tern.now()
	if now-session_at<5000 then return end
	local wanted={}
	for _,agent in agents do
	if agent.synthetic or (agent.host and agent.host.kind=="remote") then continue end
		local key=tostring(agent.pane)
		local mapping=pane_sessions[key]
		local title=titles and titles[agent.pane]
		local stale=mapping and (not mapping.at or now-(mapping.at or 0)>=30000)
		local mismatch=not mapping
			or (mapping.cwd or "")~=(agent.cwd or "")
			or (title~=nil and mapping.title~=title)
		if not mismatch and not stale then session_misses[key]=nil; continue end
		-- A stale-but-matching mapping is re-read once per 30 s window.
		local bucket=if stale and not mismatch then math.floor(now/30000) else nil
		local sig=(agent.cwd or "").."\n"..(agent.name or "").."\n"..(title or "").."\n"
			..(mapping and mapping.session or "").."\n"..(bucket and tostring(bucket) or "")
		if session_misses[key]~=sig then table.insert(wanted,{key=key,sig=sig,cwd=agent.cwd or "",title=title}) end
	end
	if #wanted==0 then return end
	session_at=now
	session_busy=true
	local ok=pcall(tern.process.run,{tern_bin,"inspect","--json"},{timeout_ms=8000},function(result,nextCx)
		session_busy=false
		if not nextCx or not result or result.status~=0 then return end
		local old=pane_sessions
		local decoded_ok, decoded = pcall(tern.json.decode, result.stdout)
		local parsed = (decoded_ok and agent_sessions.from_decoded(decoded)) or agent_sessions.parse(result.stdout)
		local at=tern.now()
		for _,mapping in parsed do mapping.at=at end
		-- OMP /new swaps the session inside the same pane: the pane keeps its place, so
		-- its old transcript snapshot, state, subagents and ordering must not leak into
		-- the new session. The old session reaches closed history through agent_history.
		for key,mapping in parsed do
			local pane=tonumber(key)
			if pane and agent_sessions.new_session(old[key],mapping) and nextCx.session:pane(pane) then
				activity[pane]=nil
				status_reads[pane]=nil
				completed_signals[pane]=nil
				subagent_rows[key]=nil
				if recency.panes[key] then
					recency.panes[key]=nil
					tern.kv.set("agent_recency",recency)
				end
				tern.kv.set("subagent_rows",subagent_rows)
			end
		end
		pane_sessions=parsed
		for _,item in wanted do
			local mapping=parsed[item.key]
			if mapping and (mapping.cwd or "")==item.cwd and (item.title==nil or mapping.title==nil or mapping.title==item.title) then
				session_misses[item.key]=nil
			else session_misses[item.key]=item.sig end
		end
	end)
	if not ok then session_busy=false end
end

-- Infos from the last full refresh: a click that only changes presentation re-renders from them.
local last_infos


-- A card's project is the folder its agent actually runs in, not the workspace's name: one
-- Tern session can hold tabs from several folders (a hub3-nx tab inside a remintor session
-- used to be labelled "remintor"). The label is the workspace name while the pane sits in the
-- workspace's own folder, else the first folder below the deepest one the session's panes share.
local function project_name(path, root, workspace)
	if type(path) ~= "string" or path == "" then return workspace end
	if not root or root == "" then return workspace end
	local base = paths.basename(root)
	if paths.under(root, path) and base and string.lower(base) == string.lower(workspace) then return workspace end
	return paths.child(paths.common_root({root, path}), path) or workspace
end

-- tern.ui.el/node copy their whole child subtree on every call (cost grows with the subtree, so a container over
-- ~60 cards, nested ~8 deep, burned 30-185 ms of Lua per render and tripped the 50 ms budget). Build the node
-- without children, then attach them by reference: same node shape, no copy.
local shallow_ui = setmetatable({
	el = function(tag, props, children)
		local node = tern.ui.el(tag, props)
		if children ~= nil then node.c = children end
		return node
	end,
	node = function(kind, props, children)
		local node = tern.ui.node(kind, props)
		if children ~= nil then node.c = children end
		return node
	end,
}, {__index = tern.ui})

local function render(cx, infos, reveal_target, visible_only)
	local tabs = cx.session:tabs()
	local layouts = {}
	for _, tab in tabs do layouts[tab.id] = cx.session:layout(tab.id) end
	local actual_focus = reveal_target or cx.session:focused()
	if actual_focus and launchers.overlay_pane() == actual_focus then
		-- The tab keeps showing the pane the overlay floats over, not the transient overlay block.
		local tab = cx.session:tab_of(actual_focus)
		if tab then focused_by_tab[tab]=launchers.overlay_owner() end
	elseif actual_focus and not owned[actual_focus] then
		local tab = cx.session:tab_of(actual_focus)
		if tab then focused_by_tab[tab]=actual_focus end
	end
	local hosts_ok, hosts = pcall(hosts_list, cx)
	if not hosts_ok then hosts={} end
	local panes=cx.session:panes()
	local data = model.build(cx.session:sessions(), tabs, panes, infos, owned, activity, layouts, focused_by_tab, hosts)
	for _, agent in data.agents do
	if agent.host and agent.host.kind == "local" and not agent.synthetic then
			agent.isolation = isolation_for(cx, agent.cwd)
			if not agent.isolation then
				local mapping = pane_sessions[tostring(agent.pane)]
				if mapping and mapping.file then agent.isolation = isolation_from_session(cx, mapping.file) end
			end
		end
	end
	-- Session roots: the deepest folder every content pane of that session shares. Cards that
	-- run elsewhere in the same workspace then name their own folder.
	local tab_by_id={}
	for _,tab in tabs do tab_by_id[tab.id]=tab end
	local session_roots, roots_by_session = {}, {}
	for _,pane in panes do
		if not owned[pane.pane] and type(pane.cwd)=="string" and paths.is_absolute(pane.cwd) then
			local tab=tab_by_id[pane.tab]
			local session=tab and tab.session
			if session then
				local list=session_roots[session]
				if list then table.insert(list,pane.cwd) else session_roots[session]={pane.cwd} end
			end
		end
	end
	for session,list in session_roots do roots_by_session[session]=paths.common_root(list) end
	for _,agent in data.agents do
		agent.project=project_name(agent.cwd,roots_by_session[agent.project_id],agent.project)
	end
	visible_agents=data.agents
	-- Re-read shared kv so a second window cannot clobber newer history.
	agent_history=tern.kv.get("agent_history") or agent_history
	if agent_history_mod.update(agent_history,data.agents,tern.now(),pane_sessions) then tern.kv.set("agent_history",agent_history) end
	data.closed=agent_history_mod.closed(agent_history,data.agents)
	-- A live agent carries its pin from its history record; dead records stay on the pin board.
	local live_history={}
	for _,entry in agent_history do if entry.live then live_history[string.format("%.0f",entry.pane or 0)]=entry end end
	for _,agent in data.agents do
		local entry=live_history[string.format("%.0f",agent.pane or 0)]
		agent.pinned=entry ~= nil and entry.pinned == true
	end
	data.pinned=agent_history_mod.pinned(agent_history)
	data.pins_open = launchers.pins_open == true
	if #data.agents>0 then
		local titles={}
		for _,pane in panes do titles[pane.pane]=pane.title end
		refresh_sessions(cx, data.agents, titles)
	end
	local session_by_tab={}
	for _,session in cx.session:sessions() do for _,tab in session.tabs do session_by_tab[tab]=session.id end end
	-- Workspaces sort by wall-clock recency of launch/work (kv survives reloads and restarts).
	local wall_ms=os.time()*1000
	local stamps_changed=false
	local function touch_workspace(id,every)
		local key=workspace_recency.key(id)
		local at=workspace_stamps[key]
		if not at or wall_ms-at>=every then workspace_stamps[key]=wall_ms;stamps_changed=true end
	end
	local focus_tab=actual_focus and cx.session:tab_of(actual_focus)
	local focus_session=focus_tab and session_by_tab[focus_tab]
	if focus_session and focus_session~=stamped_session then stamped_session=focus_session;touch_workspace(focus_session,0) end
	local live_workspaces={}
	for _,project in data.projects do
		live_workspaces[workspace_recency.key(project.id)]=true
		-- Working agents keep a workspace fresh without reshuffling it every refresh.
		if (project.busy_tabs or 0)>0 then touch_workspace(project.id,300000) end
		local count=#project.tabs
		local before=workspace_tab_counts[project.id]
		if before and count>before then touch_workspace(project.id,0) end
		workspace_tab_counts[project.id]=count
	end
	for key in workspace_stamps do if not live_workspaces[key] then workspace_stamps[key]=nil;stamps_changed=true end end
	if stamps_changed then tern.kv.set("workspace_recency",workspace_stamps) end
	workspace_recency.sort(data.projects,workspace_stamps,wall_ms)
	workspace_order_mod.sort(data.projects,workspace_order)
	workspace_view=workspace_order_mod.ids(data.projects)
	if workspace_lift and not table.find(workspace_view,workspace_lift) then workspace_lift=nil end
	local paths_changed=false
	for _,pane in panes do
		local project=session_by_tab[pane.tab]
		if project and not owned[pane.pane] and type(pane.cwd)=="string" and paths.is_absolute(pane.cwd) then
			local key=string.format("%.0f",project)
			if not project_paths[key] then project_paths[key]=pane.cwd;paths_changed=true end
		end
	end
	if paths_changed then tern.kv.set("project_paths",project_paths) end
	local tab_by_pane={}
	for _,pane in panes do if pane.tab then tab_by_pane[pane.pane]=pane.tab end end
	for _,pane in panes do if not owned[pane.pane] and pane.tab then known_agent_tabs[pane.pane]=pane.tab end end
	for _,agent in data.agents do local tab=tab_by_pane[agent.pane];if tab then known_agent_tabs[agent.pane]=tab end end
	if selected_workspace then for _,project in data.projects do project.current=project.id==selected_workspace end end
	data.hosts=hosts
	local current_host = cx.hosts:current()
	for _, host in hosts do
		if host.current or (host.id and host.id == current_host.id) or host.name == current_host.name then data.host=host; break end
	end

	data.sidebar_host = cx.hosts:current().id
	data.section_sizes = section_sizes.read(tern.kv.get("section_sizes"))
	local active=reveal_target or cx.session:focused()
	data.sidebar_pane = active and pending[cx.session:tab_of(active)]
	data.now=tern.now()
	data.quotas, data.quota_state = quotas, quota_state
	-- Tern's native inbox: panes with an unseen alert. Cheap, and exactly what the native bell counts.
	data.inbox_count = 0
	for _,pane in panes do if pane.alert then data.inbox_count += 1 end end
	data.update_ready = update_ready
	-- The status line is global: counts from this refresh plus the lowest fresh quota.
	chrome_running, chrome_waiting = data.running or 0, data.waiting or 0
	chrome_done = 0
	for _, agent in data.agents do
		if agent.state == "done" then chrome_done += 1 end
	end
	chrome_quota, chrome_quota_tone = nil, nil
	local lowest = nil
	for _, q in quotas do
		if type(q) == "table" and not q.stale and type(q.remaining) == "number" then
			if not lowest or q.remaining < lowest.remaining then lowest = q end
		end
	end
	if lowest then
		local provider = lowest.provider or "Quota"
		chrome_quota = (PROVIDER_LABELS[provider] or provider) .. " " .. tostring(math.floor(lowest.remaining * 100 + 0.5)) .. "%"
		chrome_quota_tone = if lowest.remaining < 0.1 then "error" elseif lowest.remaining < 0.25 then "warn" else "muted"
	end
	local next_key = tostring(chrome_running) .. "|" .. tostring(chrome_waiting) .. "|" .. tostring(chrome_done) .. "|" .. (chrome_quota or "")
	if next_key ~= chrome_key then
		chrome_key = next_key
		tern.chrome.refresh()
	end
	data.quota_now = if quota_epoch and quota_epoch_at then quota_epoch+tern.now()-quota_epoch_at else nil
	data.shortcuts = shortcuts
	-- Built-in Tern blocks always sit in the footer row; the picker pins extra plugin shortcuts after them.
	data.native_blocks = launchers.native
	data.sidebar_settings = sidebar_settings
	data.os = tern.runtime.os
	data.fullscreen = fullscreen_state.value
	data.workspace_expanded = workspace_expanded
	data.workspace_lift = workspace_lift
	-- The sidebar block persists disclosure toggles itself; re-read the shared kv.
	subagents_expanded = tern.kv.get("subagents_expanded") or subagents_expanded
	data.subagents_expanded = subagents_expanded
	-- One stable color slot per project name, shared by workspace rows and agents.
	project_colors_store=tern.kv.get("project_colors") or project_colors_store
	local rebound=project_colors.rebalance(project_colors_store)
	local colors_added=rebound
	local function ensure_color(name)
		local colors=project_colors_store.colors
		local before=colors and colors[name]
		local known=type(before)=="number" and before%1==0 and before>=1 and before<=project_colors.TOTAL
		local color=project_colors.ensure(project_colors_store,name)
		if color and not known then colors_added=true end
	end
	for _,project in data.projects do ensure_color(project.name) end
	for _,agent in data.agents do ensure_color(agent.project) end
	for _,entry in data.closed do ensure_color(entry.project) end
	for _,entry in data.pinned do ensure_color(entry.project) end
	if colors_added then tern.kv.set("project_colors",project_colors_store) end
	data.project_colors = project_colors_store.colors
	-- Parked panes per workspace. A parked pane has no tab, so assign it by folder: its cwd against
	-- the workspace's open panes and its saved project folder (exact folder wins, then a parent or child).
	local parked = {}
	do
		local tabs_by_project = {}
		for _,project in data.projects do
			local set={}
			for _,tab in project.tabs do set[tab.id]=true end
			tabs_by_project[project.id]=set
		end
		local function score(project, cwd)
			local value = 0
			local function consider(path)
				if type(path) ~= "string" or path == "" then return end
				local seen = paths.norm(path)
				if seen == cwd then value = 2
				elseif value < 1 and (paths.under(seen, cwd) or paths.under(cwd, seen)) then value = 1 end
			end
			consider(project_paths[string.format("%.0f", project.id)])
			local project_tabs = tabs_by_project[project.id]
			for _,pane in panes do
				if pane.tab and project_tabs[pane.tab] and not owned[pane.pane] then consider(pane.cwd) end
			end
			return value
		end
		for _,pane in panes do
			if not pane.parked or owned[pane.pane] then continue end
			local cwd = paths.norm(pane.cwd or "")
			if cwd == "" then continue end
			local best_id, best_score
			for _,project in data.projects do
				local value = score(project, cwd)
				if value > 0 and (not best_score or value > best_score) then best_id, best_score = project.id, value end
			end
			if not best_id then continue end
			local list = parked[best_id]
			if not list then list = {}; parked[best_id] = list end
			list[#list+1] = {pane=pane.pane, title=pane.title or "Block", kind=pane.kind, cwd=pane.cwd}
		end
		for _,list in parked do table.sort(list, function(a,b) return a.title < b.title end) end
	end
	data.parked = parked
	data.park_open = launchers.park_open
	-- Durable tree history: save what is open now, and offer to rebuild what a reset took away.
	local live_tree = {projects={}}
	do
		local pane_by_id = {}
		for _,pane in panes do pane_by_id[pane.pane]=pane end
		for _,project in data.projects do
			local path = roots_by_session[project.id] or project_paths[string.format("%.0f",project.id)]
			local tabs = {}
			for _,tab in project.tabs do
				local pane = pane_by_id[tab.pane]
				if not pane then continue end
				local mapping = pane_sessions[string.format("%.0f",tab.pane)]
				local layout = layouts[tab.id]
				local clean = layout and model.clean_layout(layout.root, owned)
				local tab_panes = {}
				local function leaves(node)
					if type(node) ~= "table" then return end
					if node.pane then
						local info = pane_by_id[node.pane]
						local session = pane_sessions[string.format("%.0f",node.pane)]
						tab_panes[tostring(node.pane)] = {cwd=info and info.cwd, session=session and session.session,
							title=info and info.title, kind=info and info.kind}
						return
					end
					leaves(node[1]); leaves(node[2])
				end
				leaves(clean)
				table.insert(tabs,{title=tab.name or pane.title,kind=pane.kind,cwd=pane.cwd,session=mapping and mapping.session,
					pane=tab.pane,layout=clean,panes=tab_panes})
			end
			table.insert(live_tree.projects,{name=project.name,path=path,tabs=tabs})
		end
	end
	local history_now = tern.now()
	if launchers.history.should_save(live_tree,history_now) then
		tern.kv.set("tree_history",launchers.history.merge(tern.kv.get("tree_history"),live_tree,history_now))
	end
	local restore_plan = launchers.history.plan_cached(tern.kv.get("tree_history"),live_tree,
		function(path) return tern.fs.exists(path) end,history_now)
	launchers.history_plan = restore_plan
	data.restore_tree = restore_plan.projects_count
	data.restore_tabs = restore_plan.tabs_count
	-- What the banner's hover preview rebuilds, and a compact key of it: the sidebar repaints when
	-- the plan's projects or tabs change, not only when its count does.
	data.restore_projects = restore_plan.projects
	local restore_parts = {}
	for _, project in restore_plan.projects do
		local parts = {tostring(project.name), tostring(project.path)}
		for _, tab in project.tabs or {} do parts[#parts+1] = tostring(tab.title) .. "\1" .. tostring(tab.session) end
		restore_parts[#restore_parts+1] = table.concat(parts, "\0")
	end
	data.restore_sig = table.concat(restore_parts, "\2")
	launchers.restore_sig = data.restore_sig
	local selected = cx.session:focused()
	-- True focus wins for the highlight. A background prewarm render passes reveal_target
	-- and must keep its deliberately selected content; everywhere else the visible content
	-- pane is the truth, even if a navigation intent got stuck before focus landed.
	if not reveal_target and not reveal_intent and selected and not owned[selected] and launchers.overlay_pane() ~= selected then
		selected_content = selected
	end
	if not selected_content and selected and not owned[selected] and launchers.overlay_pane() ~= selected then selected_content=selected end
	local highlight = reveal_target or reveal_intent or selected_content or selected
	reveal_intent = nil
	subtree_cache.begin()
	render_seq += 1
	local tree, sheet = view.render(shallow_ui, data, highlight, subtree_cache)
	-- Tern clears plugin sheets on a style reload while the window VM keeps running, so
	-- keep re-asserting them, but only when the sheet changed or after a minute: applying
	-- identical CSS forces a style recalculation over the whole window on every render.
	if sheet ~= arcs_sheet or tern.now() - arcs_at > 60000 then
		tern.css("quota-arcs", sheet)
		arcs_sheet, arcs_at = sheet, tern.now()
	end
	local signature = if tree == last_tree then last_signature else tern.json.encode(tree)
	last_tree, last_signature = tree, signature
	-- A prewarm render carries another tab's highlight; a resync must never serve it.
	if not reveal_target then sidebar_snapshot=signature end
	-- Every tab's sidebar shows the same global data. Updating only the focused
	-- tab's pane left a restored or reloaded visible sidebar on an old tree, so its
	-- row actions (lift/drop) never changed.
	-- A host switch remounts the other host's blocks; forget what they were sent so they get the tree again.
	local host_id=cx.hosts:current().id
	if host_id ~= rendered_host then for pane in owned do last[pane]=nil; last_structure[pane]=nil; ext.titles[pane]=nil end; apply_navigation(true) end
	rendered_host=host_id
	local force = tern.now() < force_until
	-- Slot keys in tree order plus the fields that live outside the memoized cards: while
	-- these hold, only the rebuilt cards need to travel to the block. Built lazily: a render
	-- that pushes nothing never pays for it.
	local structure
	local function get_structure()
		if structure then return structure end
		local keys={}
		local function walk(node)
			if type(node)~="table" then return end
			local p=node.p
			if type(p)=="table" and type(p.key)=="string" then
				local key=p.key
				if string.sub(key,1,3)=="ws:" or string.sub(key,1,4)=="tab:" or string.sub(key,1,6)=="agent:" or string.sub(key,1,7)=="closed:" then
					keys[#keys+1]=key
				end
			end
			for _,c in node.c or {} do walk(c) end
		end
		walk(tree)
		local flags={tostring(data.workspace_lift), tostring(data.sidebar_host), tostring(data.quota_state), tostring(data.host and data.host.name)..tostring(data.host and data.host.state)}
		for name, on in data.workspace_expanded or {} do if on then flags[#flags+1]=name end end
		for name, on in data.sidebar_settings or {} do flags[#flags+1]=name.."="..tostring(on) end
		for _,name in data.workspace_view or {} do flags[#flags+1]=name end
		-- The pin board overlays the list outside the scroller: its open state, count and card
		-- contents are not tree nodes, so any change needs a full tree rather than a patch.
		flags[#flags+1]="pins="..tostring(data.pins_open).."="..#(data.pinned or {})
		for _,entry in data.pinned or {} do
			flags[#flags+1]=tostring(entry.pane).."="..tostring(entry.pinned_at).."="..tostring(entry.name).."="..tostring(entry.project).."="..tostring(entry.model).."="..tostring(entry.session)
		end
		-- The restore banner and its hover preview live outside the tree nodes: their plan needs a full
		-- tree so the banner appears, changes and vanishes instead of waiting on a patch.
		flags[#flags+1]="restore="..tostring(data.restore_tree).."="..tostring(data.restore_sig)
		structure=table.concat(keys,"\n").."|"..table.concat(flags,"\n")
		return structure
	end
	local changes=subtree_cache.changed()
	-- Quota clusters are not tree nodes, so a patch cannot carry them; too many slots is cheaper as a full tree.
	local patchable=#changes>0 and #changes<=24
	for _,key in changes do if string.sub(key,1,6)=="quota:" then patchable=false; break end end
	local abouts
	local function push(pane)
		if is_canvas[pane] then
			local now=tern.now()
			local host=host_of(cx,"panes",pane) or cx.hosts:current()
			local token=placement.owner.token(host and host.kind,cx:window_key(),host and host.name,placement.owner.principal(host))
			if not abouts then
				abouts={}
				for _,c in cx.canvas:list() do abouts[c.pane]=c.about end
			end
			local about=abouts[pane]
			local other,age,lease=placement.owner.observe(pane,about,now)
			if not placement.owner.decide(token,other,age) then
				last[pane]=nil
				last_structure[pane]=nil
				return
			end
			local sig=placement.owner.fingerprint(signature)
			if lease and lease.w==token and lease.s==sig and last[pane]==signature and not force then
				if placement.owner.due(pane,now) then
					local ok=pcall(cx.canvas.set,cx.canvas,pane,{about=placement.owner.lease(token,now,signature)})
					if ok then placement.owner.wrote(pane,now) end
				end
				return
			end
			local ok=pcall(cx.canvas.set,cx.canvas,pane,{view=tree,about=placement.owner.lease(token,now,signature)})
			if ok then
				placement.owner.wrote(pane,now)
				last[pane], last_structure[pane] = signature, get_structure()
			end
			return
		end
		local block_host=host_of(cx,"panes",pane) or cx.hosts:current()
		if block_host and block_host.kind=="remote" then
			last[pane]=nil
			return
		end
		-- A small patch when only cards changed; the full tree when the shell changed, nothing
		-- changed, or too many slots did.
		if patchable and synced[pane]==render_seq-1 and last_structure[pane]==get_structure() and last[pane]~=signature then
			local slots={}
			for _,key in changes do slots[key]=subtree_cache.node(key) end
			local value=tern.json.encode({slots=slots})
			local ok=pcall(function() cx.session:event(pane,{ev="action",act="switchboard.sidebar.patch",value=value}) end)
			if ok then last[pane], last_structure[pane] = signature, get_structure() end
			return
		end
		-- A sidebar pane can outlive its program for a poll; one dead pane
		-- must not abort the updates for every other sidebar.
		local ok=pcall(function() cx.session:event(pane,{ev="action",act="switchboard.sidebar.update",value=signature}) end)
		if ok then last[pane], last_structure[pane] = signature, get_structure() end
	end
	-- Only the visible sidebar needs the tree now. Every other tab's block (often dozens) would each
	-- apply and diff a full tree per change, stalling animations; they catch up, oldest first, a couple
	-- per render.
	-- A prewarm render is built for a background tab (reveal_target): it must not overwrite
	-- the visible sidebar's tree, whose highlight belongs to the real focus.
	local visible_sidebar = actual_focus and pending[cx.session:tab_of(actual_focus)]
	for pane in owned do
		if pane == visible_sidebar then
			if is_canvas[pane] then
				if not reveal_target then push(pane) end
			elseif not reveal_target and (force or last[pane] ~= signature) then push(pane) end
		elseif pane == data.sidebar_pane then
			if is_canvas[pane] or force or last[pane] ~= signature then push(pane) end
		end
	end
	for pane in owned do if last[pane]==signature then synced[pane]=render_seq end end
	-- Background sidebars are left stale on purpose: each push costs a big JSON decode and a
	-- full tree diff in that block's own VM, and the next time its tab is shown the render that
	-- focuses it pushes the current tree before it is seen.
	if visible_only then for pane in owned do if pane ~= visible_sidebar then last[pane]=nil end end end
	-- Titles travel as one cheap action, not with the tree: a background sidebar must be
	-- named even though its tree is left stale on purpose.
	local titles
	for tab_id,pane in pending do
		titles=titles or ext.title_map(data.projects)
		local label=titles[tab_id] or "Switchboard"
		if ext.titles[pane]~=label then
			ext.titles[pane]=label
			if is_canvas[pane] then pcall(cx.canvas.set,cx.canvas,pane,{title=label})
			else pcall(function() cx.session:event(pane,{ev="action",act="switchboard.sidebar.title",value=label}) end) end
		end
	end
end

-- Tern drops plugin sheets on a style reload and on every plugin reload, and the native
-- rail (with its own tab list and 212px panel offset) shows until this is back. Send it at
-- load and with every refresh (idempotent), not only once the first poll has run.
apply_navigation = function(force)
	if not force and tern.now() - nav_at < 15000 then return end
	nav_at = tern.now()
	tern.css("navigation", [[
	:root { --vt-room:0px !important; --vt-w:0px !important; }
	:root #panel, :root #widgetbar { left:0 !important; }
	:root #sidebar, :root #tabbar { display:none !important; pointer-events:none !important; }
	.tn-pane:has(.switchboard) .tn-veil { display:none !important; }
	.tn-pane:has(.switchboard), .tn-pane:has(.switchboard) .tn-body,
	.tn-pane:has(.switchboard) .tv, .tn-pane:has(.switchboard) .tv-cover,
	.tn-pane:has(.switchboard) .sf-main, .tn-pane:has(.switchboard) .sf-unfocused {
		opacity:1 !important; filter:none !important;
	}
	.tn-pane:has(.switchboard) .tn-head { display:none !important; }
	.tn-pane:has(.switchboard) .tn-body { border-radius:var(--cp-corner) !important; }
	]])
end
if enabled then apply_navigation(true) end

-- Give one sidebar-less tab on the current host its sidebar per refresh, so switching to it
-- (natively or by changing host) shows a finished tab instead of a bare one that grows a
-- sidebar a frame later. Native blocks can only open on the current host, so other hosts'
-- tabs cannot be prepared from here.
local function prewarm_next(cx)
	local host=cx.hosts:current()
	local focused_tab=cx.session:focused() and cx.session:tab_of(cx.session:focused())
	for _,tab in cx.session:tabs() do
		if tab.id~=focused_tab and not pending[tab.id] and not creating[tab.id] then
			local owner=host_of(cx,"panes",tab.pane)
			local shape=owner and owner.id==host.id and cx.session:layout(tab.id)
			local content=shape and placement.first(model.clean_layout(shape.root,owned))
			if content then
				local keep=active_sidebar
				pcall(place,cx,content,true)
				active_sidebar=keep
				return
			end
		end
	end
end

-- Cheap fingerprint of one table's top-level fields. Nested tables count by length only.
local function fingerprint(t)
	local out = {}
	for k, v in t do
		if type(v) == "table" then table.insert(out, tostring(k) .. "=#" .. #v)
		else table.insert(out, tostring(k) .. "=" .. tostring(v)) end
	end
	return table.concat(out, ",")
end

local KEY_SEP = "\30"
local function cell(value)
	if type(value) == "table" then
		return table.concat({tostring(value.label), tostring(value.text), tostring(value.summary)}, "\31")
	end
	return tostring(value)
end

-- The miniature layout's shape, so a split move repaints without a heartbeat.
local function shape_key(tree)
	if type(tree) ~= "table" then return "-" end
	if tree.pane then return tostring(tree.pane) end
	return tostring(tree.split) .. tostring(tree.ratio) .. "(" .. shape_key(tree[1]) .. "|" .. shape_key(tree[2]) .. ")"
end

-- Pane fields a card row prints, including the nested running command line.
local function pane_key(pane)
	return fingerprint(pane) .. KEY_SEP .. tostring(pane.running and pane.running.line)
		.. KEY_SEP .. tostring(pane.last and pane.last.line) .. KEY_SEP .. tostring(pane.last and pane.last.status)
		.. KEY_SEP .. tostring(pane.error)
end

-- One agent record's card content: state, snapshot steps, todo, children, labels.
local function record_key(record)
	if type(record) ~= "table" then return "-" end
	local snapshot = record.snapshot
	local out = {
		tostring(record.state), tostring(record.updated_at), tostring(record.finished_at),
		tostring(record.progress_completed_at), tostring(record.unseen),
		tostring(record.unavailable), tostring(record.empty_transcript),
	}
	if type(snapshot) == "table" then
		local todo = snapshot.todo
		table.insert(out, tostring(todo and todo.done) .. "/" .. tostring(todo and todo.total))
		table.insert(out, tostring(snapshot.response ~= nil))
		for _, step in snapshot.steps or {} do
			table.insert(out, tostring(step.label) .. "\31" .. tostring(step.tool) .. "\31" .. tostring(step.status))
		end
	end
	for _, child in record.subagents or {} do
		table.insert(out, table.concat({
			tostring(child.id), tostring(child.state), tostring(child.title), tostring(child.model), tostring(child.pane),
			cell(child.error or child.latest_step or child.step or child.summary or child.result),
		}, "\31"))
	end
	return table.concat(out, KEY_SEP)
end

local function hosts_key(cx)
	local out = {}
	for _, host in hosts_list(cx) do
		table.insert(out, table.concat({tostring(host.id), tostring(host.kind), tostring(host.state), tostring(host.name), tostring(host.current)}, "\31"))
	end
	return table.concat(out, KEY_SEP)
end

local function quotas_key()
	local out = {}
	for _, q in quotas do
		if type(q) == "table" then
			table.insert(out, table.concat({tostring(q.provider), tostring(q.label), tostring(q.remaining), tostring(q.stale), tostring(q.reset_at)}, "\31"))
		end
	end
	return table.concat(out, KEY_SEP)
end

-- Everything a render shows that a background pass can change. Cheap to build over
-- ~60 cards: string joins only, no json. A changed step label repaints on the next poll.
-- Pin state lives in kv rather than the live infos; keep it inline: window.luau rides
-- Luau's 200 top-level local limit, and one more top-level helper stops the plugin loading.
local function screen_key(cx, infos)
	local pins = {}
	for _, entry in tern.kv.get("agent_history") or {} do
		if entry.pinned then
			table.insert(pins, table.concat({tostring(entry.at), tostring(entry.pane), tostring(entry.pinned_at), tostring(entry.live),
				tostring(entry.name), tostring(entry.project), tostring(entry.model), tostring(entry.session)}, "\31"))
		end
	end
	local parts = {
		tostring(cx.session:focused()), tostring(selected_content), hosts_key(cx),
		tostring(quota_epoch), tostring(quota_state), quotas_key(), tostring(update_ready),
		fingerprint(sidebar_settings), tostring(workspace_lift),
		fingerprint(workspace_expanded), fingerprint(subagents_expanded), table.concat(pins, KEY_SEP),
		-- The pin board is window state, not render data: toggling it must repaint the sidebars.
		tostring(launchers.pins_open),
		-- The restore banner and its preview: a changed plan (or none) repaints on the next pass.
		tostring(launchers.restore_sig), tostring(launchers.history_plan and launchers.history_plan.projects_count),
	}
	for _, tab in cx.session:tabs() do
		local layout = cx.session:layout(tab.id)
		table.insert(parts, fingerprint(tab) .. KEY_SEP .. shape_key(layout and layout.root))
	end
	for _, pane in cx.session:panes() do table.insert(parts, pane_key(pane)) end
	for _, info in infos do
		table.insert(parts, fingerprint(info) .. KEY_SEP .. record_key(activity[info.pane]))
	end
	return table.concat(parts, "\n")
end

-- Placement and tab bookkeeping. Returns false when it ended in a jump away from a closed tab.
local function structure_pass(cx, prewarm)
	apply_navigation(false)
	discover(cx)
	local adopted,adopt_err=pcall(ext.adopt,cx)
	if not adopted then tern.log.warn("switchboard: adopt failed: " .. tostring(adopt_err)) end
	local target = cx.session:focused()
	if target and owned[target] then
		local tab=cx.session:tab_of(target)
		local shape=tab and cx.session:layout(tab)
		if shape and not model.clean_layout(shape.root,owned) then
			closed_tabs_to_check[tab]=true
			jump_after_close(cx)
			return false
		end
	end
	if target and not owned[target] then place(cx, target) end
	if prewarm then prewarm_next(cx) end
	return true
end

-- Runs one step under the changing guard. A failure backs off 5 s instead of pausing refreshes.
local function guarded(cx, step)
	if tern.now() < retry_at then return end
	if not enabled or changing or not ready then return end
	if not cx.session:focused() then return end
	changing = true
	local ok, err = pcall(step)
	changing = false
	if not ok then
		-- A closed remote tab can make one pass fail (a host or layout in flight).
		-- Retry instead of pausing until the user runs Show again.
		retry_at = tern.now() + 5000
		tern.css("navigation", "")
		cx:toast("error", "Switchboard refresh failed", tostring(err))
	end
end

-- Repaints now. User actions use this: a deferred render waits behind the timer hook, which a budget
-- pause holds, so the old highlight would stay on screen.
local function present_now(cx)
	terminal_scan.step = "present_now"
	local t = tern.now()
	local infos = all_infos(cx)
	t = lap("present all_infos", t)
	local fresh = sample(cx, infos, false)
	t = lap("present sample", t)
	last_infos = infos
	local ok, err = pcall(render, cx, infos)
	lap("present render", t)
	if not ok then tern.log.warn("switchboard render failed: " .. tostring(err)); return end
	-- render() reconciles selected_content with the true focus; key it afterwards so the
	-- gate reflects the tree that was actually pushed.
	rendered_key, rendered_at = screen_key(cx, infos), tern.now()
	-- A card that just appeared gets its first transcript read on the next tick, then
	-- repaints so it does not sit on "Loading activity…" until the poll.
	if fresh > 0 then
		tern.timer(0, function(nextCx)
			if not nextCx then return end
			sample(nextCx, infos, true)
			if enabled and ready and not changing then present_now(nextCx) end
		end)
	end
end

-- User paths (navigate, sidebar actions, close, lift) place and repaint in the same callback.
refresh = function(cx)
	if enabled and not ext.vt then ext.vt=true; pcall(cx.command,cx,"tabs:vertical") end
	guarded(cx, function()
		if structure_pass(cx, false) then present_now(cx) end
	end)
end

-- Skips the render when nothing it shows changed; after 10 s it repaints time-based text.
local function render_background(cx, infos)
	local key = screen_key(cx, infos)
	local now = tern.now()
	if key == rendered_key and now - rendered_at < 10000 then return end
	if key ~= rendered_key then tern.log.debug("switchboard: content changed, repainting") end
	local from = tern.now()
	terminal_scan.step = "background render"
	local ok, err = pcall(render, cx, infos)
	lap("background render", from)
	if not ok then tern.log.warn("switchboard render failed: " .. tostring(err)); return end
	rendered_key, rendered_at = screen_key(cx, infos), now
end

-- Background pass in three ticks, so no callback stacks placement, sampling and rendering.
local function background_refresh(cx)
	guarded(cx, function()
		local from = tern.now()
		terminal_scan.step = "structure_pass"
		local passed = structure_pass(cx, false)
		lap("structure_pass", from)
		if not passed then return end
		-- One heavy step per tick (prewarm, all_infos and sample each take 40+ ms on a big board): stacked in one
		-- callback they were the plugin's most frequent timer-budget trips.
		tern.timer(0, function(warmCx)
			if not warmCx then return end
			guarded(warmCx, function()
				terminal_scan.step = "prewarm_next"
				local t = tern.now()
				prewarm_next(warmCx)
				lap("prewarm_next", t)
			end)
			tern.timer(0, function(infoCx)
				if not infoCx then return end
				guarded(infoCx, function()
					terminal_scan.step = "background all_infos"
					local t = tern.now()
					local infos = all_infos(infoCx)
					lap("background all_infos", t)
					tern.timer(0, function(sampleCx)
						if not sampleCx then return end
						guarded(sampleCx, function()
							terminal_scan.step = "background sample"
							local t2 = tern.now()
							local fresh = sample(sampleCx, infos, false)
							lap("background sample", t2)
							last_infos = infos
							-- The render tick below follows the read tick, so a new card paints with content.
							if fresh > 0 then
								tern.timer(0, function(nextCx) if nextCx then sample(nextCx, infos, true) end end)
							end
							tern.timer(0, function(renderCx)
								if renderCx then render_background(renderCx, infos) end
							end)
						end)
					end)
				end)
			end)
		end)
	end)
end

local function restore(cx)
	local focused=cx.session:focused()
	local tab=focused and cx.session:tab_of(focused)
	local current=tab and pending[tab]
	local shape=tab and cx.session:layout(tab)
	local width=shape and placement.share(shape.root,current)
	if width then sidebar_share=math.clamp(width,ext.min_share,0.6); tern.kv.set("native_sidebar_share",sidebar_share) end
	enabled = false
	if ext.vt then ext.vt=nil; pcall(cx.command,cx,"tabs:horizontal") end
	tern.kv.set("enabled", false)
	tern.css("navigation", "")
	tern.css("quota-arcs", "")
	discover(cx)
	for pane in owned do cx.layout:close(pane) end
	owned, last, pending, is_canvas, creating, width_seen, applied_share = {}, {}, {}, {}, {}, {}, {}
	active_sidebar=nil
end

local function prewarm_agent_tab(cx,target)
	local tab=cx.session:tab_of(target)
	if not tab then return end
	discover(cx)
	if pending[tab] then return end
	place(cx,target,true)
	render(cx,agent_infos(cx,cx.session:panes()),target)
end

-- Read a shallow transcript index first, then only the actual task subtrees.
-- A deep read from the start of a long transcript can exhaust its node budget
-- before reaching current task calls, leaving an old set of children frozen.
-- One 5000-node surface read allocates enough Lua to trip the timer budget; with many panes a
-- due-time alone always has another pane ready, so all panes share one 5 s cooldown (the newest
-- `subagent_read_at` is the last read, so no separate clock is kept).
local function read_native_subagents(cx)
 local now=tern.now()
 local latest=-math.huge
 for _,record in activity do
  local at=record.subagent_read_at
  if at and at>latest then latest=at end
 end
 if now-latest < 5000 then return end
 local wall=os.time()*1000
 local pick,oldest
 for pane,record in activity do
  local due=(record.subagent_read_at or -math.huge)+(if record.state=="working" or #(record.subagents or {})>0 then 15000 else 60000)
 if not record.synthetic and not record.harness_key and due<=now and (not pick or due<oldest) then pick,oldest=pane,due end
 end
 if not pick then return end
 local record=activity[pick]
 record.subagent_read_at=now
 local ok,index=pcall(function()return cx.session:surface(pick,{root="main",depth=1,nodes=5000})end)
 if not ok then return end
 local roots=subagents.task_roots(index)
 if #roots==0 then return end
 record.subagent_cursor=((record.subagent_cursor or 0)%#roots)+1
 local root=roots[record.subagent_cursor]
 local read_ok,surface=pcall(function()return cx.session:surface(pick,{root=root,depth=3,nodes=1000})end)
 if not read_ok then return end
 local children=subagents.clean(subagents.from_surface(surface,record.subagents,now,wall),wall)
 if tern.json.encode(children)~=tern.json.encode(record.subagents) then
  record.subagents=children
  subagent_rows[string.format("%.0f",pick)]=children
  tern.kv.set("subagent_rows",subagent_rows)
  refresh_due=true
 end
end

-- `later`: the click came from a native sidebar block, which already moved its own highlight.
-- Then the frame is released as soon as the tab is focused and the repaint (which may spawn a
-- sidebar block for the tab and push a whole tree) runs on the next tick instead of holding it.
-- Tell the sidebar block which card is authoritative (a few bytes, no tree push).
local function confirm_select(cx, pane)
	local tab=cx.session:tab_of(pane)
	local block=tab and pending[tab]
	if block and not is_canvas[block] then
		pcall(function() cx.session:event(block,{ev="action",act="switchboard.sidebar.select",value=tostring(pane)}) end)
	end
end

local function navigate(cx,requested,later)
	if not requested then return false end
	-- Never trust the tracked selection to mean "already shown": a stale highlight used to
	-- swallow clicks. Every click re-asserts the session and the focus below.
	local info = cx.session:pane(requested)
	if not info then
		cx:toast("info","Agent is no longer open")
		refresh(cx)
		return false
	end
	if not use_host(cx,host_of(cx,"panes",requested)) then return false end
	changing=true
	selected_workspace=nil
	selected_content = requested
	local tab=cx.session:tab_of(requested)
	local here=cx.session:focused()
	local same_tab=tab~=nil and here~=nil and cx.session:tab_of(here)==tab
	reveal_intent=requested
	if tab then focused_by_tab[tab]=requested end
	if tab and not later then pcall(prewarm_agent_tab,cx,requested) end
	if tab then
		for _,row in cx.session:tabs() do
			if row.id==tab and row.session~=cx.sessions:current().id then cx.sessions:switch(row.session);break end
		end
	end
	if not tab and info.parked then pcall(cx.layout.unpark,cx.layout,requested) end
	cx.layout:focus(requested)
	local landed=cx.session:focused()==requested
	if not landed then
		selected_content=nil
		-- A session switch can apply on the next frame, so the first focus attempt may be too
		-- early. Retry once, then confirm the selection from where the focus actually is.
		-- Paused: the retry would run minutes late and steal focus from a newer selection; the
		-- repaint below shows the real focus and a late-landing focus event repaints again.
		if not timer_paused then
			tern.timer(0, function(nextCx)
				if not nextCx or not nextCx.session:pane(requested) then return end
				local want=nextCx.session:tab_of(requested)
				if want then
					for _,row in nextCx.session:tabs() do
						if row.id==want and row.session~=nextCx.sessions:current().id then nextCx.sessions:switch(row.session);break end
					end
				end
				nextCx.layout:focus(requested)
				local ok=nextCx.session:focused()==requested
				if ok then selected_content=requested end
				confirm_select(nextCx, nextCx.session:focused() or requested)
				if enabled and ready and not changing then refresh(nextCx) end
			end)
		end
	else
		confirm_select(cx, requested)
	end
	changing=false
	if later and same_tab then
		-- Nothing to repaint: the block moved its own highlight and the window tree did not change.
		-- Send the authoritative pane anyway (a few bytes) so a focus that landed elsewhere cannot
		-- leave the previous card selected.
		reveal_intent=nil
		rendered_at=tern.now()
	elseif later and not timer_paused then
		tern.timer(0,function(nextCx)
			if nextCx and enabled and ready then refresh(nextCx) end
		end)
	else
		refresh(cx)
	end
	return true
end

jump_after_close=function(cx)
	changing=true
	local must_jump=false
	local panes=cx.session:panes()
	for tab in closed_tabs_to_check do
		local content=false
		for _,pane in panes do if pane.tab==tab and not owned[pane.pane] then content=true;break end end
		if not content then
			must_jump=true
			local sidebar=pending[tab]
			if sidebar and cx.session:pane(sidebar) then
				closing_empty_tabs[tab]=true
				cx.layout:close(sidebar)
			end
		end
	end
	closed_tabs_to_check={}
	changing=false
	if not must_jump then return end
	local target=close_target.select(visible_agents,cx.session:panes(),cx.session:tabs(),cx.session:sessions(),nil,owned,cx.hosts:list(),cx.hosts:current().id)
	if target then enabled=true;if navigate(cx,target) then return end end
	for _,session in cx.session:sessions() do
		if string.lower(session.name)=="default" then
			cx.sessions:switch(session.id)
			cx.layout:new_tab({cwd=paths.home(tern.getenv)})
			enabled=true;refresh(cx);return
		end
	end
	cx.sessions:create({name="Default",cwd=paths.home(tern.getenv)})
	enabled=true;refresh(cx)
end

tern.route.link(function(link,cx)
 if string.sub(link.url,1,22)=="switchboard://sidebar/" then
  if sidebar_route then return sidebar_route(link,cx) end
  return {handled=true}
 end
 return nil
end)

local function shortcut_guide(cx)
	local effective=cx.actions:keys()
	local function key_hint(action)
		local chords=keyboard.chords(effective,action)
		for i,chord in chords do
			if tern.runtime.os=="macos" then
				chord=string.gsub(string.gsub(string.gsub(string.gsub(chord,"alt%+","⌥"),"shift%+","⇧"),"ctrl%+","⌃"),"meta%+","⌘")
			end
			chords[i]=chord
		end
		return if #chords>0 then table.concat(chords," · ") else "Command palette"
	end
	local items={}
	for _,entry in {
		{"next-agent","Next agent"},{"previous-agent","Previous agent"},
		{"inbox","Tern needs you"},
	} do
		local id="plugin.switchboard." .. entry[1]
		table.insert(items,{label=entry[2],detail=key_hint(id),command=entry[1]})
	end
	for index,agent in visible_agents do
		if index>9 then break end
		table.insert(items,{label=agent.name,group="Jump to agent",detail=key_hint("plugin.switchboard.agent-" .. index),pane=agent.pane})
	end
	cx:pick({items=items,placeholder="Switchboard shortcuts"}):next(function(item,err,nextCx)
		if err or not item or not nextCx then return end
		if item.pane then navigate(nextCx,item.pane)
		elseif item.command=="next-agent" then navigate(nextCx,keyboard.next(visible_agents,nextCx.session:focused()))
		elseif item.command=="previous-agent" then navigate(nextCx,keyboard.previous(visible_agents,nextCx.session:focused()))
		elseif item.command=="inbox" then nextCx:command("inbox") end
	end)
end

local function sidebar_width_menu(cx)
	local items={}
	for _,percent in {12,14,16,18,20,22,24,28,32,40} do
		table.insert(items,{label=tostring(percent) .. "% of window",share=percent/100,current=math.abs(sidebar_share-percent/100)<0.01})
	end
	cx:pick({items=items,placeholder="Sidebar width · or drag Tern's divider"}):next(function(item,_,nextCx)
		if not item then return end
		sidebar_share=item.share
		tern.kv.set("native_sidebar_share",sidebar_share)
		local focus=nextCx.session:focused()
		local tab=focus and nextCx.session:tab_of(focus)
		local pane=tab and pending[tab]
		if tab and pane then placement.size(nextCx,tab,pane,sidebar_share); applied_share[pane]=sidebar_share; width_seen[pane]=placement.share(nextCx.session:layout(tab).root,pane) end
		refresh(nextCx)
	end)
end

local function sidebar_setting_on(name, default)
	local value=sidebar_settings[name]
	return if value==nil then default else value==true
end

local function settings_menu(cx)
	local items={
		{label="High contrast (outdoor)", detail="Same dark design, tuned for direct sunlight: solid backdrop, brighter text and status colors, stronger selection and borders", toggle="high_contrast", default=false, current=sidebar_setting_on("high_contrast",false)},
		{label="Place sidebar on the right", detail="Content and files stay on the left", toggle="right_side", default=false, current=sidebar_setting_on("right_side",false)},
		{label="Show closed agents", detail="Remembered agents that closed, until the broom clears them", toggle="closed", default=true, current=sidebar_setting_on("closed",true)},
		{label="Show current step", detail="The latest tool step on each agent card", toggle="steps", default=true, current=sidebar_setting_on("steps",true)},
		{label="Show host badges", detail="Local or remote host marker on agent cards", toggle="hosts", default=true, current=sidebar_setting_on("hosts",true)},
		{label="Workspaces from all hosts", detail="List every host's workspaces under its name; off shows the current host only", toggle="all_hosts", default=true, current=sidebar_setting_on("all_hosts",true)},
		{label="Show agent status", detail="Running, needs input or finished on agent cards", toggle="card_status", default=true, current=sidebar_setting_on("card_status",true)},
		{label="Show state labels", detail="Off keeps the state icon and gives the session name more width", toggle="card_state_text", default=true, current=sidebar_setting_on("card_state_text",true)},
		{label="Show project name", detail="The project line on agent cards", toggle="card_project", default=true, current=sidebar_setting_on("card_project",true)},
		{label="Show model name", detail="The model line on agent cards", toggle="card_model", default=true, current=sidebar_setting_on("card_model",true)},
		{label="Show isolation badge", detail="Checkout or worktree marker on agent cards", toggle="card_isolation", default=true, current=sidebar_setting_on("card_isolation",true)},
		{label="Show todo progress", detail="The task bar under agent cards", toggle="card_todo", default=true, current=sidebar_setting_on("card_todo",true)},
		{label="Show tab subtitle", detail="The branch or path line under tab titles", toggle="tab_meta", default=true, current=sidebar_setting_on("tab_meta",true)},
		{label="Show subagent dropdown", detail="The disclosure under parent agent cards", toggle="subagents", default=true, current=sidebar_setting_on("subagents",true)},
		{label="Show plugin shortcuts row", detail="The launcher row above the footer", toggle="launchers", default=true, current=sidebar_setting_on("launchers",true)},
		{label="Show provider quotas", detail="The provider rings in the footer", toggle="quotas", default=true, current=sidebar_setting_on("quotas",true)},
		{label="Show Switchboard header", detail="The logo row at the top; hide it to give agents another row", toggle="brand", default=true, current=sidebar_setting_on("brand",true)},
		{label="Content padding", detail=tostring(math.max(0,math.min(12,math.floor(tonumber(sidebar_settings.padding) or 5))) ) .. " px around sections and cards", action="padding"},
		{label="Vertical spacing", detail=({[0]="Tight",[1]="Snug",[2]="Comfortable",[3]="Roomy"})[math.max(0,math.min(3,math.floor(tonumber(sidebar_settings.spacing) or 2)))] .. " · rows, cards and section gaps", action="spacing"},
		{label="Auto-close idle agent tabs", detail=ext.autoclose.describe(ext.autoclose.hours(sidebar_settings)) .. " without activity · they stay in Closed and Search", action="autoclose"},
		{label="Keyboard shortcuts", detail="Open the shortcut helper", action="shortcuts"},
		{label="Sidebar width", detail=tostring(math.floor(sidebar_share*100+0.5)) .. "% of window", action="width"},
	}
	cx:pick({items=items,placeholder="Switchboard settings"}):next(function(item,err,nextCx)
		if err or not item or not nextCx then return end
		if item.toggle then
			sidebar_settings[item.toggle]=not sidebar_setting_on(item.toggle,item.default)
			tern.kv.set("sidebar_settings",sidebar_settings)
			refresh(nextCx)
			settings_menu(nextCx)
		elseif item.action=="shortcuts" then shortcut_guide(nextCx)
		elseif item.action=="width" then sidebar_width_menu(nextCx)
		elseif item.action=="spacing" then
			local current=math.max(0,math.min(3,math.floor(tonumber(sidebar_settings.spacing) or 2)))
			local choices={}
			for value,label in {[0]="Tight",[1]="Snug",[2]="Comfortable",[3]="Roomy"} do
				table.insert(choices,{label=label,detail=if value==0 then "Most rows on screen" elseif value==2 then "Default" elseif value==3 then "Most breathing room" else nil,value=value,current=value==current})
			end
			table.sort(choices,function(a,b) return a.value<b.value end)
			nextCx:pick({items=choices,placeholder="Vertical spacing"}):next(function(choice,_,after)
				if not after or not choice or choice.value==nil then return end
				sidebar_settings.spacing=choice.value
				tern.kv.set("sidebar_settings",sidebar_settings)
				refresh(after)
			end)
		elseif item.action=="padding" then
			local current=math.max(0,math.min(12,math.floor(tonumber(sidebar_settings.padding) or 5)))
			local choices={}
			for _,value in {0,1,2,3,4,5,6,8} do
				table.insert(choices,{label=if value==0 then "No padding" else tostring(value) .. " px",value=value,current=value==current})
			end
			table.insert(choices,{label="Custom…",detail="Type a value from 0 to 12 px",action="custom"})
			nextCx:pick({items=choices,placeholder="Sidebar and card padding"}):next(function(choice,_,after)
				if not after or not choice then return end
				local function set(value)
					sidebar_settings.padding=value
					tern.kv.set("sidebar_settings",sidebar_settings)
					refresh(after)
				end
				if choice.action=="custom" then
					after:prompt({placeholder="Padding in px (0–12)"}):next(function(value,_,done)
						if not done then return end
						local n=tonumber(value)
						if not n or n<0 or n>12 then
							done:toast("error","Padding must be a number from 0 to 12","Nothing changed.")
							return
						end
						set(math.floor(n))
					end)
				elseif choice.value ~= nil then
					set(choice.value)
				end
			end)
		elseif item.action=="autoclose" then
			local current=ext.autoclose.hours(sidebar_settings)
			local choices={}
			for _,choice in ext.autoclose.CHOICES do
				table.insert(choices,{label=choice.label,detail=choice.detail,hours=choice.hours,current=choice.hours==current})
			end
			nextCx:pick({items=choices,placeholder="Auto-close idle agent tabs after"}):next(function(choice,_,after)
				if not after or not choice or choice.hours==nil then return end
				sidebar_settings.auto_close_hours=choice.hours
				tern.kv.set("sidebar_settings",sidebar_settings)
				after:toast("success","Auto-close: " .. ext.autoclose.describe(choice.hours))
				refresh(after)
			end)
		end
	end)
end

local function new_project_tab(cx,project,path)
	if not use_host(cx,host_of(cx,"sessions",project)) then return end
	project_paths[string.format("%.0f",project)]=path
	tern.kv.set("project_paths",project_paths)
	selected_workspace=nil;selected_content=nil
	local function open(c)
		changing=true
		local ok,err=pcall(function() c.layout:new_tab({cwd=path}) end)
		changing=false
		if not ok then c:toast("error","Could not open project tab",tostring(err)) end
		refresh(c)
	end
	if cx.sessions:current().id==project then open(cx); return end
	-- A session switch applies on the next frame; a tab opened in the same callback lands in the old workspace.
	pcall(cx.sessions.switch,cx.sessions,project)
	tern.timer(0,function(nextCx) if nextCx then open(nextCx) end end)
end
tern.override("new_tab",function(cx)
	if not selected_workspace then return false end
	local project=selected_workspace
	local path=project_paths[string.format("%.0f",project)]
	if path then new_project_tab(cx,project,path);return true end
	-- Older empty sessions do not expose a folder through the SDK. Remember a
	-- chosen root once instead of silently inheriting an unrelated pane's cwd.
	local owner=host_of(cx,"sessions",project) or cx.hosts:current()
	if tern.runtime.os=="macos" and owner.kind=="local" then
		tern.process.run({"/usr/bin/osascript","-e",'POSIX path of (choose folder with prompt "Choose this project’s folder")'}, {timeout_ms=600000},function(result,nextCx)
			if result.status==0 and nextCx and selected_workspace==project then
				new_project_tab(nextCx,project,(string.gsub(result.stdout,"[\r\n]+$","")))
			end
		end)
	else
		cx:prompt({placeholder="Project folder — absolute path"}):next(function(value,err,nextCx)
			if not err and nextCx and type(value)=="string" and paths.is_absolute(value) and selected_workspace==project then new_project_tab(nextCx,project,value) end
		end)
	end
	return true
end)
tern.override("close_tab",function(cx)
	local pane=cx.session:focused()
	local tab=pane and cx.session:tab_of(pane)
	if tab then closing_native_tabs[tab]=true end
	return false
end)

-- Closing a tab's last content pane leaves its sidebar alone at full width until the close event
-- is handled. Move to the next target first, then close the pane and its sidebar out of sight.
-- Busy panes fall through to Tern's own close so its confirmation still applies.
local function close_tab_row(cx,tab)
	local shape=cx.session:layout(tab)
	local target=shape and placement.first(model.clean_layout(shape.root,owned))
	if target and navigate(cx,target) and cx.session:tab_of(cx.session:focused())==tab then cx:command("close_tab") end
end

local function close_last_pane(cx)
	local pane=cx.session:focused()
	-- The overlay block parks the pane it covers; closing it puts that pane back instead of tearing the tab down.
	if pane and launchers.is_overlay(cx,pane) then launchers.finish(cx); refresh(cx); return true end
	local tab=pane and not owned[pane] and cx.session:tab_of(pane)
	local sidebar=tab and pending[tab]
	if not sidebar then return false end
	local info=cx.session:pane(pane)
	if info and info.busy then return false end
	for _,item in cx.session:panes() do
		if item.tab==tab and item.pane~=pane and not owned[item.pane] then return false end
	end
	for _,agent in visible_agents do
		if agent.pane==pane and agent.state~="idle" and agent.state~="done" then return false end
	end
	local target=close_target.select(visible_agents,cx.session:panes(),cx.session:tabs(),cx.session:sessions(),tab,owned,cx.hosts:list(),cx.hosts:current().id)
	if not target or not navigate(cx,target) then return false end
	closing_empty_tabs[tab]=true
	cx.layout:close(pane)
	pcall(cx.layout.close,cx.layout,sidebar)
	return true
end
for _,id in {"close","close_pane"} do pcall(tern.override,id,close_last_pane) end

-- Projects stay in Workspaces until manually closed from Switchboard. Tern otherwise
-- auto-closes a session as soon as its last tab ends (close_empty_sessions defaults to on).
local keep_projects_at = -math.huge
local function keep_projects_in(cx)
	pcall(function()
		if cx.settings and cx.settings:get("close_empty_sessions") ~= false then
			cx.settings:set("close_empty_sessions", false)
		end
	end)
	keep_projects_at = tern.now()
end

local function show_sidebar(cx)
	keep_projects_in(cx)
	if close_check then close_check:cancel(); close_check=nil end
	ready = true
	force_until = tern.now() + 3000
	last={}
	for tab,pane in pending do if not cx.session:pane(pane) then pending[tab]=nil end end
	enabled = true
	tern.kv.set("enabled", true)
	refresh(cx)
end
tern.command({id="show", title="Show Switchboard sidebar", run=show_sidebar})
local function toggle_sidebar(cx)
	if enabled then restore(cx) else show_sidebar(cx) end
end
tern.command({id="toggle", title="Toggle Switchboard sidebar", run=toggle_sidebar})
tern.command({id="sb", title="SB: toggle Switchboard sidebar", run=toggle_sidebar})
-- Hide or show Switchboard's sidebar in place. ⌘B is the menu item View > Hide Sidebar, which Tern disables
-- (and still lets swallow the key) unless the window has side tabs, so refresh() switches to side tabs: the
-- plugin already hides both tab strips. Then ⌘B starts toggle_sidebar and the override below runs.
-- With Switchboard off the key runs Tern's own sidebar toggle.
ext.collapse=function(cx)
	if not enabled then cx:command("toggle_sidebar"); return end
	ext.collapsed=not ext.collapsed
	tern.kv.set("sidebar_collapsed",ext.collapsed)
	tern.log.warn("switchboard: sidebar collapsed=" .. tostring(ext.collapsed))
	ext.drag={}
	if ext.collapsed then
		-- Tern keeps a pane at least 10% wide, so a shrunk pane leaves an empty strip: close the panes instead
		-- (restore's teardown without bringing Tern's own sidebar back) and let the next expand recreate them.
		local focused=cx.session:focused()
		local tab=focused and cx.session:tab_of(focused)
		local shape=tab and cx.session:layout(tab)
		local width=shape and pending[tab] and placement.share(shape.root,pending[tab])
		if width then sidebar_share=math.clamp(width,ext.min_share,0.6); tern.kv.set("native_sidebar_share",sidebar_share) end
		discover(cx)
		for pane in owned do pcall(cx.layout.close,cx.layout,pane) end
		owned, last, pending, is_canvas, creating, width_seen, applied_share = {}, {}, {}, {}, {}, {}, {}
		active_sidebar=nil
		return
	end
	applied_share={}
	last={}
	force_until=tern.now()+3000
	refresh(cx)
end
tern.command({id="collapse", title="Switchboard: hide or show the sidebar", run=ext.collapse})
pcall(tern.override,"toggle_sidebar",function(cx) ext.collapse(cx); return true end)
-- Rebuilds the projects a daemon reset took away from the saved tree; their agent tabs are kept as
-- resumable Closed cards, so a restore never spawns a dozen omp processes on its own.
launchers.restore_tree = function(cx)
	local plan = launchers.history_plan
	if not plan or #(plan.projects or {}) == 0 then
		cx:toast("info","Saved tree matches what is open","Nothing to restore.")
		return
	end
	local queue = {}
	for _,project in plan.projects do table.insert(queue,project) end
	local projects,kept,tabs,agents = 0,0,0,0
	-- Rebuilding every saved split would spawn dozens of omp processes; agent panes are the only leaves
	-- worth restoring (a shell-only split is just blank panes). Everything beyond the budget stays Closed.
	local tab_budget,agent_budget = 15,12
	local function seed(project)
		for _,tab in project.tabs or {} do
			local sessions={}
			if type(tab.panes)=="table" then
				for _,pane in tab.panes do
					if type(pane)=="table" and type(pane.session)=="string" then table.insert(sessions,pane.session) end
				end
			end
			if type(tab.session)=="string" then table.insert(sessions,tab.session) end
			for _,session in sessions do
				local known=false
				for _,entry in agent_history do if entry.session==session then known=true;break end end
				if not known then
					table.insert(agent_history,1,{pane=nil,name=tab.title or project.name,project=project.name,
						cwd=tab.cwd or project.path,session=session,at=tern.now(),live=false})
					kept+=1
				end
			end
		end
	end
	local function spec_for(tab,project)
		local function leaf(node)
			if type(node) ~= "table" then return {launch={cwd=project.path}} end
			if node.pane then
				local info = type(tab.panes)=="table" and tab.panes[tostring(node.pane)]
				if type(info)=="table" and type(info.session)=="string" and agent_budget > 0 then
					agent_budget -= 1
					agents += 1
					return {launch={cwd=info.cwd or project.path,
						command=string.format("%q --resume %s",omp_cmd(nil),info.session)}}
				end
				return {launch={cwd=(type(info)=="table" and info.cwd) or project.path}}
			end
			if type(node[1])~="table" or type(node[2])~="table" then return {launch={cwd=project.path}} end
			return {split=node.split,ratio=node.ratio,[1]=leaf(node[1]),[2]=leaf(node[2])}
		end
		return leaf(tab.layout)
	end
	local function open_tabs(nextCx,project)
		for _,tab in project.tabs or {} do
			if tabs >= tab_budget or agent_budget <= 0 then break end
			if not launchers.history.has_agents(tab) then continue end
			local ok,id = pcall(nextCx.layout.tab,nextCx.layout,spec_for(tab,project),{focus=false})
			if ok and id then
				tabs += 1
				pcall(nextCx.layout.name_tab,nextCx.layout,id,tab.title)
			end
		end
	end
	local function step(nextCx)
		if not nextCx then return end
		local project = table.remove(queue,1)
		if not project then
			tern.kv.set("agent_history",agent_history)
			launchers.history.invalidate_plan()
			refresh(nextCx)
			nextCx:toast("success","Restored saved tree",
				tostring(projects).." projects · "..tostring(tabs).." tab"..(if tabs==1 then "" else "s")..
				" · "..tostring(agents).." agent"..(if agents==1 then "" else "s").." resumed · "..tostring(kept).." kept in Closed")
			return
		end
		local session
		pcall(function() session = launchers.session_id(nextCx.sessions:create({name=project.name,cwd=project.path})) end)
		projects += 1
		seed(project)
		tern.timer(0,function(later)
			if not later then return end
			if session and later.sessions:current().id ~= session then pcall(later.sessions.switch,later.sessions,session) end
			-- The session switch applies a frame late; open its tabs after that.
			tern.timer(0,function(final)
				if not final then return end
				open_tabs(final,project)
				step(final)
			end)
		end)
	end
	step(cx)
end

-- Forward declaration: new-chat-tab's run closure refers to it before the definition line is reached.
local workspace_for_path
tern.command({id="new-chat-tab", title="Switchboard: new chat in a new tab", run=function(cx)
	local focused=cx.session:focused()
	local path
	local pane=focused and cx.session:pane(focused)
	if pane then path=pane.cwd end
	for _,agent in cx.agents:list() do if agent.pane==focused then path=agent.cwd end end
	local host=host_of(cx,"panes",focused)
	if not use_host(cx,host) then return end
	-- A new chat belongs to the workspace that owns its folder; open it there, creating one if needed.
	local path=path or paths.home(tern.getenv)
	local owner=workspace_for_path(cx,path)
	local created=false
	if not owner and path~="" and tern.fs.exists(path) then
		local name=paths.basename(path)
		local ok,session=pcall(function() return launchers.session_id(cx.sessions:create({name=name,cwd=path})) end)
		if ok and session then owner=session;created=true end
	end
	local function open(nextCx)
		local tab=nextCx.layout:new_tab({cwd=path,command=omp_cmd(host)},{focus=true})
		if not tab then nextCx:toast("error","Could not open a chat tab"); return end
		-- The tab reaches the layout on the next frame; ordering it immediately is a no-op.
		ext.order_timer=tern.timer(100,function(later)
			ext.order_timer=nil
			if later then pcall(function() later.layout:order_tab(tab,1) end) end
		end)
	end
	if created or (owner and owner~=cx.sessions:current().id) then
		pcall(cx.sessions.switch,cx.sessions,owner)
		tern.timer(0,function(nextCx) if nextCx then open(nextCx) end end)
	else open(cx) end
end})
tern.command({id="restore", title="Restore Tern sidebar", run=restore})
tern.command({id="usage", title="Switchboard: refresh provider quotas", run=function(cx) read_usage(cx, true) end})
tern.chrome.status(function(_pane)
	local segments = {}
	if chrome_running and chrome_running > 0 then
		table.insert(segments, {text = tostring(chrome_running) .. " running", tone = "ok", icon = "timer"})
	end
	if chrome_waiting and chrome_waiting > 0 then
		table.insert(segments, {text = tostring(chrome_waiting) .. " need", tone = "warn", icon = "inbox", command = "plugin.switchboard.inbox"})
	end
	if chrome_done and chrome_done > 0 then
		table.insert(segments, {text = tostring(chrome_done) .. " done", tone = "accent", icon = "check"})
	end
	if chrome_quota then
		table.insert(segments, {text = chrome_quota, tone = chrome_quota_tone, command = "plugin.switchboard.usage"})
	end
	if #segments == 0 then return nil end
	return segments
end)
tern.command({id="local-host", title="Switchboard: local host", run=function(cx)
	for _,host in cx.hosts:list() do
		if host.kind=="local" and host.state=="connected" then
			if not host.current then cx.hosts:switch(host.id); refresh(cx) end
			return
		end
	end
end})
-- Reopens an omp session (`entry` = {session,cwd,name,host display name}) in a new tab of the workspace that owns its folder.
function ext.resume_session(cx,entry)
	local resume=entry.session
	if type(resume)~="string" or not string.match(resume,"^[%w%-]+$") then cx:toast("error","Invalid session id"); return end
	local host
	for _,item in cx.hosts:list() do if item.name==entry.host then host=item; break end end
	if not use_host(cx,host) then return end
	-- A remote tab runs its command through that host's shell, so it resolves `omp` itself.
	-- Open it in the workspace that owns the folder, not wherever focus happens to be.
	local owner=workspace_for_path(cx,entry.cwd)
	local created=false
	if not owner and type(entry.cwd)=="string" and entry.cwd~="" and tern.fs.exists(entry.cwd) then
		local name=paths.basename(entry.cwd)
		local ok,session=pcall(function() return launchers.session_id(cx.sessions:create({name=name,cwd=entry.cwd})) end)
		if ok and session then owner=session;created=true end
	end
	local launch={cwd=entry.cwd,command=string.format("%q --resume %s",omp_cmd(host),resume)}
	if created or (owner and owner~=cx.sessions:current().id) then
		-- A session switch applies on the next frame; a tab opened in the same callback lands in the old workspace.
		pcall(cx.sessions.switch,cx.sessions,owner)
		tern.timer(0,function(nextCx)
			if not nextCx then return end
			if not nextCx.layout:new_tab(launch,{focus=true}) then nextCx:toast("error","Could not resume " .. (entry.name or resume)) end
			refresh(nextCx)
		end)
		return
	end
	local tab=cx.layout:new_tab(launch,{focus=true})
	if not tab then cx:toast("error","Could not resume " .. (entry.name or resume)); return end
	refresh(cx)
end

-- OMP keeps one folder per project under its sessions root, which any pane's session file reveals.
function ext.sessions_root()
	for _,mapping in pane_sessions do
		local file=type(mapping.file)=="string" and string.match(mapping.file,"%.jsonl$") and mapping.file
		local root=file and paths.parent(paths.parent(file))
		-- A file directly inside a filesystem root reveals no project folder above it.
		if root and paths.parent(root) then return root end
	end
	return paths.clean(paths.home(tern.getenv)) .. "/.omp/agent/sessions"
end

-- One entry per OMP session file ({dir,title,cwd,id,updated}), read from each file's first 2 KB: project folders,
-- titles and ids are searchable without touching transcripts. A click handler gets 50 ms, so the index is built
-- by a background timer in short slices (about 15 ms each) and search only reads what is cached.
ext.meta={}
-- The newest-first session list the browse picker shows, built once per index change in a tick of its own:
-- sorting and labelling hundreds of sessions inside the click handler would break its 50 ms budget.
function ext.build_browse()
	local all,count={},0
	for path in ext.meta do all[path]=1; count+=1 end
	local items=ext.search.disk_items({all},ext.meta,{},200)
	for _,item in items do
		local folder=paths.basename(item.cwd) or ""
		if folder and not string.find(string.lower(item.label),string.lower(folder),1,true) then item.label=item.label .. "  ·  " .. folder end
		item.labeled=true
	end
	ext.browse,ext.browse_count=items,count
end
function ext.index_tick(cx)
	local from=tern.now()
	local delay=150
	if ext.browse_due then
		ext.browse_due=false
		ext.build_browse()
		ext.index_clock=tern.timer(120000,ext.index_tick)
		return
	end
	local scan=ext.scan
	if not scan then
		local root=ext.sessions_root()
		local ok,dirs=pcall(tern.fs.list,root)
		if ok then
			scan={root=root,dirs=dirs,next_dir=1,queue={},seen={}}
			ext.scan=scan
		else
			delay=120000
		end
	end
	if scan then
		while tern.now()-from<15 do
			local path=table.remove(scan.queue)
			if path then
				local read_ok,text=pcall(tern.fs.read,path,2048)
				local header=if read_ok then ext.search.session_header(text,tern.json.decode) else {}
				local info=ext.search.path_info(path)
				header.id=header.id or info.id
				header.updated=header.updated or info.started
				header.dir=paths.basename(paths.parent(path))
				ext.meta[path]=header
			elseif scan.next_dir<=#scan.dirs then
				local dir=scan.dirs[scan.next_dir]
				scan.next_dir+=1
				if string.sub(dir,1,1)~="." then
					local files_ok,files=pcall(tern.fs.list,scan.root .. "/" .. dir)
					for _,file in (if files_ok then files else {}) do
						-- Same spelling as the paths ripgrep reports, so counts and headers share one key.
						local full=paths.clean(scan.root) .. "/" .. dir .. "/" .. file
						if string.sub(file,-6)==".jsonl" and string.sub(file,1,1)~="." and not ext.meta[full] then table.insert(scan.queue,full) end
					end
				end
			else
				-- Finished: rebuild the browse list if anything changed, and look for new sessions again in two minutes.
				ext.scan=nil
				delay=120000
				local count=0
				for _ in ext.meta do count+=1 end
				if count~=ext.browse_count then ext.browse_due=true; delay=100 end
				break
			end
		end
	end
	ext.index_clock=tern.timer(delay,ext.index_tick)
end
ext.index_clock=tern.timer(3000,ext.index_tick)


-- Workspaces and sessions, tiered: open (working or waiting), idle (live idle, closed, pinned), then every
-- other OMP session on disk. `counts` are per-term transcript hit counts, or nil to skip the disk tier.
function ext.show_search_results(cx,query,counts,mode)
	local agents={}
	for _,agent in visible_agents do
		local mapping=pane_sessions[tostring(agent.pane)]
		table.insert(agents,{pane=agent.pane,name=agent.name,project=agent.project,cwd=agent.cwd,model=agent.model,state=agent.state,
			host=agent.host,synthetic=agent.synthetic,pinned=agent.pinned,
			session=if mapping and mapping.session and (mapping.cwd or "")==(agent.cwd or "") then mapping.session else nil})
	end
	local projects={}
	if mode=="workspaces" then
		local first_pane={}
		for _,pane in cx.session:panes() do
			if not owned[pane.pane] and pane.tab~=nil and not first_pane[pane.tab] then first_pane[pane.tab]=pane.pane end
		end
		local tab_rows={}
		for _,tab in cx.session:tabs() do tab_rows[tab.id]=tab end
		for _,session in cx.session:sessions() do
			local tabs={}
			for _,id in session.tabs do
				local tab=tab_rows[id]
				if tab and first_pane[id] then table.insert(tabs,{id=id,name=tab.name or tab.title,pane=focused_by_tab[id] or first_pane[id]}) end
			end
			table.insert(projects,{id=session.id,name=session.name,current=session.current==true,tabs=tabs,host=host_of(cx,"sessions",session.id)})
		end
	end
	local history=agent_history
	local disk,hits={},nil
	if mode~="workspaces" then
		local exclude={}
		for _,agent in agents do if agent.session then exclude[agent.session]=true end end
		for _,entry in history do if entry.session then exclude[entry.session]=true end end
		local meta=ext.meta
		local terms=ext.search.terms(query)
		if not counts or #terms==0 then
			-- Browse: the prebuilt newest-first list, minus sessions already shown as agents.
			if not ext.browse then cx:toast("info","Still indexing sessions…","They will appear in a moment.") end
			for _,item in (ext.browse or {}) do
				if not (item.session and exclude[item.session]) then table.insert(disk,item) end
			end
		else
			-- Titles, folders and ids count as hits next to transcript text, so a project name finds its sessions.
			for index,term in terms do
				counts[index]=counts[index] or {}
				for path,header in meta do
					local haystack=string.lower((header.title or "") .. "\n" .. (header.cwd or "") .. "\n" .. header.dir .. "\n" .. (header.id or ""))
					if string.find(haystack,term,1,true) then counts[index][path]=(counts[index][path] or 0)+30 end
				end
			end
			hits=ext.search.disk_hits(counts)
			disk=ext.search.disk_items(counts,meta,exclude,40)
		end
	end
	local locals={}
	for _,item in ext.search.local_items(query,{agents=agents,closed=agent_history_mod.closed(history),pinned=agent_history_mod.pinned(history),projects=projects,content_hits=hits}) do
		if (item.tier=="workspace")==(mode=="workspaces") then table.insert(locals,item) end
	end
	local items=ext.search.pick_items(locals,disk)
	-- The picker filters on labels only, so the project folder rides in the label.
	for _,item in items do
		local folder=paths.basename(item.cwd) or ""
		if item.kind~="workspace" and not item.labeled and folder and not string.find(string.lower(item.label),string.lower(folder),1,true) then
			item.label=item.label .. "  ·  " .. folder
		end
	end
	if mode~="workspaces" and query=="" then
		table.insert(items,1,{label="Search inside session transcripts…",detail="Full-text search of every OMP session",group="Search",icon="search",kind="content"})
	end
	if #items==0 then cx:toast("info",if mode=="workspaces" then "No workspaces match" else "No agents or sessions match",query); return end
	local local_host
	for _,host in cx.hosts:list() do if host.kind=="local" then local_host=host.name; break end end
	local placeholder=if mode=="workspaces" then "Search workspaces" elseif query=="" then "Agent tabs and sessions" else "Results for " .. query
	cx:pick({items=items,placeholder=placeholder,icon="search",action="open"}):next(function(item,err,nextCx)
		if err or not item or not nextCx then return end
		-- Show the target in the sidebar first: its workspace unfolds, then navigate focuses the tab and highlights its card.
		local function reveal(pane,workspace,bump)
			if not workspace then
				local tab=nextCx.session:tab_of(pane)
				for _,row in nextCx.session:tabs() do if row.id==tab then workspace=row.session; break end end
			end
			if workspace and workspace_expanded[tostring(workspace)]~=true then
				workspace_expanded[tostring(workspace)]=true
				tern.kv.set("workspace_expanded",workspace_expanded)
			end
			-- Plugin UI cannot be scrolled, so the card is lifted to the top of its state group instead.
			if bump then
				recency.next+=1
				recency.panes[string.format("%.0f",pane)]=recency.next
				if activity[pane] then activity[pane].recent_order=recency.next end
				tern.kv.set("agent_recency",recency)
			end
			navigate(nextCx,pane)
		end
		-- A session already open in some tab is focused, never opened twice.
		local function open_pane(session)
			for key,mapping in pane_sessions do
				local pane=tonumber(key)
				if mapping.session==session and pane and not owned[pane] and nextCx.session:pane(pane) then return pane end
			end
			return nil
		end
		if item.kind=="content" then ext.search_contents(nextCx)
		elseif item.kind=="workspace" then
			if item.pane then reveal(item.pane,item.project_id)
			elseif use_host(nextCx,host_of(nextCx,"sessions",item.project_id)) then
				pcall(nextCx.sessions.switch,nextCx.sessions,item.project_id)
				selected_workspace=item.project_id
				workspace_expanded[tostring(item.project_id)]=true
				tern.kv.set("workspace_expanded",workspace_expanded)
				refresh(nextCx)
			end
		elseif item.kind=="agent" then reveal(item.pane,nil,true)
		elseif item.session then
			local live=open_pane(item.session)
			if live then reveal(live,nil,true)
			else ext.resume_session(nextCx,{session=item.session,cwd=item.cwd,name=item.name or item.label,host=if item.kind=="disk" then local_host else item.host}) end
		else
			nextCx:toast("info","This agent cannot be reopened","Only OMP sessions have a transcript to resume.")
		end
	end)
end

-- Agents and workspaces: a picker filled up front, so Tern's own per-keystroke filtering is the live search.
function ext.open_search(cx,mode)
	ext.show_search_results(cx,"",nil,mode)
end

-- Full-text search of transcripts: prompts for a query, counts hits per term with ripgrep (grep as fallback).
function ext.search_contents(cx)
	local mode="agents"
	cx:prompt({placeholder="Search inside sessions (words are ANDed)",icon="search",action="search"}):next(function(query,err,nextCx)
		if err or type(query)~="string" or not nextCx then return end
		query=string.gsub(string.gsub(query,"^%s+",""),"%s+$","")
		local terms=ext.search.terms(query)
		local root=ext.sessions_root()
		if #terms==0 or not tern.fs.exists(root) then ext.show_search_results(nextCx,query,nil,mode); return end
		nextCx:toast("info","Searching sessions…",query)
		local counts,pending,failed={},#terms,false
		local function settle(index,stdout,later)
			counts[index]=ext.search.parse_counts(stdout or "",root)
			pending-=1
			if pending>0 then return end
			if failed then (later or nextCx):toast("info","Session search is limited","Install ripgrep (rg) for faster, complete transcript search.") end
			ext.show_search_results(later or nextCx,query,counts,mode)
		end
		for index,term in terms do
			local function run(bin,fallback)
				local ok=pcall(tern.process.run,ext.search.count_argv(bin,term,root),{timeout_ms=30000},function(result,later)
					if result.status>1 or result.timed_out then tern.log.warn("switchboard: session search exit " .. tostring(result.status) .. " " .. string.sub(result.stderr or "",1,200)) end
					if result.status>1 and result.stdout=="" and fallback then failed=true; run(fallback,nil); return end
					settle(index,result.stdout,later)
				end)
				if not ok then
					if fallback then failed=true; run(fallback,nil) else settle(index,"",nil) end
				end
			end
			run(executables.rg_bin(),"/usr/bin/grep")
		end
	end)
end

tern.command({id="search",title="Switchboard: search agent tabs and sessions",run=function(cx) ext.open_search(cx,"agents") end})
tern.command({id="search-workspaces",title="Switchboard: search workspaces",run=function(cx) ext.open_search(cx,"workspaces") end})
tern.command({id="search-contents",title="Switchboard: search inside session transcripts",run=function(cx) ext.search_contents(cx) end})

tern.command({id="next-agent",title="Switchboard: next agent",run=function(cx)navigate(cx,keyboard.next(visible_agents,cx.session:focused()))end})
tern.command({id="previous-agent",title="Switchboard: previous agent",run=function(cx)navigate(cx,keyboard.previous(visible_agents,cx.session:focused()))end})
tern.command({id="shortcuts",title="Switchboard: keyboard shortcuts",run=shortcut_guide})
tern.command({id="inbox",title="Switchboard: Tern needs you",run=function(cx)cx:action("inbox")end})
tern.command({id="restore-tree",title="Switchboard: restore saved tree",run=function(cx)launchers.restore_tree(cx)end})
for _,binding in {{"alt+j","next-agent"},{"alt+k","previous-agent"},{"alt+shift+n","new-chat-tab"},{"alt+/","shortcuts"},{"alt+shift+s","toggle"},{"alt+shift+b","collapse"}} do
	tern.bind(binding[1],"plugin.switchboard." .. binding[2])
end
for index=1,9 do
	tern.command({id="agent-" .. index,title="Switchboard: agent " .. index,run=function(cx)navigate(cx,keyboard.at(visible_agents,index))end})
	tern.bind("alt+shift+" .. index,"plugin.switchboard.agent-" .. index)
end

-- The workspace whose panes or saved project folder best match `path`: an exact folder wins, then a parent or
-- child folder. Nil when nothing matches (the caller keeps the focused workspace).
function workspace_for_path(cx, path)
	if type(path) ~= "string" or path == "" then return nil end
	local wanted = paths.norm(path)
	local tab_session = {}
	for _, tab in cx.session:tabs() do tab_session[tab.id] = tab.session end
	local name_by_session = {}
	for _, session in cx.session:sessions() do name_by_session[session.id] = string.lower(session.name or "") end
	local score = {}
	local function consider(session, folder)
		if not session or type(folder) ~= "string" or folder == "" then return end
		local seen = paths.norm(folder)
		local value = 0
		if seen == wanted then
			value = 2
		elseif paths.under(seen, wanted) then
			-- The target folder is inside this workspace. A broad parent pane (a home or a Developer root
			-- holding every project) must not claim every subfolder: only a workspace rooted at its own
			-- name (Developer/Structor for "Structor") owns descendants.
			if string.lower(paths.basename(seen) or "") == (name_by_session[session] or "") then value = 1 end
		elseif paths.under(wanted, seen) then
			-- The workspace is inside the target: a child project is a plausible owner of that folder.
			value = 1
		end
		if value > (score[session] or 0) then score[session] = value end
	end
	for _, pane in cx.session:panes() do
		if not owned[pane.pane] then consider(tab_session[pane.tab], pane.cwd) end
	end
	for _, session in cx.session:sessions() do consider(session.id, project_paths[string.format("%.0f", session.id)]) end
	local current = cx.sessions:current().id
	local best, best_score
	for session, value in score do
		if not best_score or value > best_score or (value == best_score and session == current) then best, best_score = session, value end
	end
	return best
end

-- A tab opened outside Switchboard (tern DIR, a shell, a script) lands in Tern's fallback "Default" workspace even
-- when its folder belongs to a project. Move such a one-pane tab into that project's workspace. Matches only a
-- workspace's saved folder or the folder of a pane already in it. A workspace claims subfolders only when its folder is named like it (Developer/Structor for "Structor"), so a broad Developer or home workspace never swallows them; anything unmatched stays in Default.
ext.adopt=function(cx)
	if tern.now()-(ext.adopt_at or 0)<5000 then return end
	ext.adopt_at=tern.now()
	local defaults={}
	for _,session in cx.session:sessions() do if session.name=="Default" then defaults[session.id]=true end end
	if next(defaults)==nil then return end
	local home=paths.norm(paths.home(tern.getenv))
	local tab_session,content,roots,agent_cwd={},{},{},{}
	-- An agent pane may report no folder of its own; the agent list knows where it runs.
	for _,agent in cx.agents:list() do if type(agent.cwd)=="string" and agent.cwd~="" then agent_cwd[agent.pane]=agent.cwd end end
	local function cwd_of(pane) local value=agent_cwd[pane.pane] or pane.cwd; return if type(value)=="string" and value~="" then value else nil end
	for _,tab in cx.session:tabs() do tab_session[tab.id]=tab.session end
	for _,pane in cx.session:panes() do
		if pane.tab and not owned[pane.pane] then
			content[pane.tab]=content[pane.tab] or {}
			table.insert(content[pane.tab],pane)
			local session=tab_session[pane.tab]
			local folder=cwd_of(pane)
			if session and not defaults[session] and folder then
				roots[session]=roots[session] or {}
				table.insert(roots[session],{folder=folder,exact=true})
			end
		end
	end
	for _,session in cx.session:sessions() do
		local saved=project_paths[string.format("%.0f",session.id)]
		if not defaults[session.id] and saved then
			roots[session.id]=roots[session.id] or {}
			table.insert(roots[session.id],{folder=saved,exact=false,own=string.lower(paths.basename(saved) or "")==string.lower(session.name or "")})
		end
	end
	local current=cx.hosts:current().id
	for tab,panes in content do
		local pane=panes[1]
		local host=#panes==1 and defaults[tab_session[tab]] and host_of(cx,"panes",pane.pane)
		local cwd=cwd_of(pane)
		if host and host.id==current and cwd then
			local wanted,best,best_score=paths.norm(cwd),nil,0
			for session,list in roots do
				for _,root in list do
					local seen=paths.norm(root.folder)
					local value=if seen==wanted then 2 elseif root.own and seen~=home and seen~="" and paths.under(seen,wanted) then 1 else 0
					if value>best_score then best,best_score=session,value end
				end
			end
			if best then
				tern.log.warn(string.format("switchboard: moving tab %s (%s) from Default into workspace %s",tostring(tab),cwd,tostring(best)))
				pcall(cx.layout.move_to_new_tab,cx.layout,pane.pane,best,{focus=false})
				return
			end
		end
	end
end
local function sidebar_action(ev, cx)
	-- Runs a palette action only when Tern currently offers it; a disabled plugin action says why instead of failing.
	local function run_action(id,label)
		for _, action in cx.actions:list() do
			if action.id == id and action.available then cx:action(id); return true end
		end
		cx:toast("info", "Enable " .. label .. " in Tern Settings → Plugins")
		return false
	end
	-- A footer click focuses the sidebar block, and blocks open beside the focused block: move to this tab's
	-- content pane first, or the new block lands beside the sidebar.
	local function focus_content()
		local focused = cx.session:focused()
		if not use_host(cx,host_of(cx,"panes",focused)) or not focused then return nil end
		if owned[focused] then
			local tab = cx.session:tab_of(focused)
			for _, p in cx.session:panes() do
				if p.tab == tab and not owned[p.pane] then cx.layout:focus(p.pane); return p.pane end
			end
		end
		return focused
	end
	if ev.owner ~= PLUGIN_ID then return false end
	-- The pin board dismisses on any action but its own: navigating away should not leave it floating.
	local keep_pins = ev.act == "toggle-pins" or string.match(ev.act,"^pin%-") ~= nil or string.match(ev.act,"^unpin%-pin:") ~= nil
	if not keep_pins then launchers.pins_open = nil end
	if ev.act == "toggle-pins" then
		launchers.pins_open = if launchers.pins_open then nil else true
		refresh(cx)
		return true
	end
	local park_target = string.match(ev.act,"^park%-open:(%d+)$")
	if park_target then
		-- A click pins the card open until the badge is clicked again or another workspace action runs.
		launchers.park_open = if launchers.park_open == park_target then nil else park_target
		refresh(cx)
		return true
	end
	launchers.park_open = nil
	if ev.act == "switchboard.sidebar.resync" then
		if ev.pane and sidebar_snapshot then
			pcall(function() cx.session:event(ev.pane,{ev="action",act="switchboard.sidebar.update",value=sidebar_snapshot}) end)
			last[ev.pane], last_structure[ev.pane] = sidebar_snapshot, nil
		end
		return true
	end
	-- Click on a closed agent card: reopen its omp session in a new tab. The id is
	-- validated here and comes from the durable session, never from typed text.
	local resume=string.match(ev.act,"^resume%-session:([%w%-]+)$")
	if resume then
		local entry
		for _,item in agent_history do if item.session==resume then entry=item; break end end
		if not entry then cx:toast("info","Session is no longer in history"); return true end
		ext.resume_session(cx,entry)
		return true
	end
	local pin_pane=string.match(ev.act,"^pin%-agent:(.+)$")
	if pin_pane then
		-- Re-read: another window may have written history since the last render.
		local history=tern.kv.get("agent_history") or {}
		local found=false
		for _,entry in history do
			if entry.live == true and string.format("%.0f",entry.pane or 0) == pin_pane then
				entry.pinned=not entry.pinned
				entry.pinned_at=if entry.pinned then tern.now() else nil
				found=true
				break
			end
		end
		if found then
			tern.kv.set("agent_history",history)
			agent_history=history
		else
			cx:toast("info","Agent is no longer live")
		end
		refresh(cx)
		return true
	end
	-- Pin a closed agent from its history card. The ref comes from the view: a session id when
	-- known, else `at` (or its index in the closed list) and pane.
	local closed_ref = string.match(ev.act,"^pin%-closed:(.+)$")
	if closed_ref then
		-- Re-read: another window may have written history since the last render.
		local history = tern.kv.get("agent_history") or {}
		local session = string.match(closed_ref,"^s:(.+)$")
		local at, pane = string.match(closed_ref,"^a:(%d+):(%d+)$")
		local target, position, same_pane = nil, 0, nil
		for _, entry in agent_history_mod.closed(history) do
			position += 1
			if session then
				if entry.session == session then target = entry; break end
			elseif string.format("%.0f",entry.pane or 0) == pane then
				if string.format("%.0f",entry.at or position) == at then target = entry; break end
				-- Index fallback: the view may drop duplicate cards, shifting positions; the pane still names the agent.
				same_pane = same_pane or entry
			end
		end
		target = target or same_pane
		if target then
			target.pinned = true
			target.pinned_at = tern.now()
			tern.kv.set("agent_history",history)
			agent_history = history
		else
			cx:toast("info","Agent is no longer in history")
		end
		refresh(cx)
		return true
	end
	local unpin_ref = string.match(ev.act,"^unpin%-pin:(.+)$")
	if unpin_ref then
		local history = tern.kv.get("agent_history") or {}
		local session = string.match(unpin_ref,"^s:(.+)$")
		local at, pane = string.match(unpin_ref,"^a:(%d+):(%d+)$")
		local target
		-- Same order and refs the view built: sorted pins, session or `at` (or index) and pane.
		for index, entry in agent_history_mod.pinned(history) do
			if session then
				if entry.session == session then target = entry; break end
			elseif string.format("%.0f",entry.pane or 0) == pane
				and (string.format("%.0f",entry.at or index) == at or string.format("%.0f",index) == at) then
				target = entry
				break
			end
		end
		if target then
			target.pinned = nil
			target.pinned_at = nil
			tern.kv.set("agent_history",history)
			agent_history = history
			-- Keep the board open after an unpin: a hover-opened board must not vanish under the
			-- pointer and let the click land on the agent card's close x behind it.
			launchers.pins_open = if #agent_history_mod.pinned(history) == 0 then nil else true
		end
		refresh(cx)
		return true
	end
	local hub_parent=string.match(ev.act,"^hub:(%d+)$")
	if hub_parent then
		local pane=tonumber(hub_parent)
		if pane then
			cx.layout:focus(pane)
			cx:run(pane,"/hub\r")
		end
		return true
	end
	local parent_id=string.match(ev.act,"^subagents:(%d+)$")
	if parent_id then
	 subagents_expanded = tern.kv.get("subagents_expanded") or subagents_expanded
	 subagents_expanded[parent_id]=not subagents_expanded[parent_id]
	 tern.kv.set("subagents_expanded",subagents_expanded)
	 -- Presentation-only change: re-render the visible sidebar from the last infos; other tabs'
	 -- sidebars catch up on the next poll instead of delaying this click.
	 if not (last_infos and pcall(render,cx,last_infos,nil,true)) then refresh(cx) end
	 return true
	end
	local parent,encoded=string.match(ev.act,"^subagent:(%d+):(.+)$")
	if parent then
	 local id=string.gsub(encoded,"%%(%x%x)",function(hex) return string.char(tonumber(hex,16)) end)
	 local parent_pane=tonumber(parent)
	 local child
	 for _,item in (activity[parent_pane] and activity[parent_pane].subagents) or {} do
	  if tostring(item.id)==id then child=item;break end
	 end
	 if not child then cx:toast("info","Subagent is no longer available");return true end
	 local later = ev.pane ~= nil and not is_canvas[ev.pane]
	 if navigate(cx,parent_pane,later) then
	  local surface=cx.session:surface(parent_pane,{root="dock",nodes=300})
	  local event=subagents.focus_event(surface,id)
	  if event then cx.session:event(parent_pane,event)
	  else cx:toast("info","Native subagent chat is not available","The parent’s OMP composer is not mounted yet. Try again once it is ready.") end
	 end
	 return true
	end
	local requested = tonumber(string.match(ev.act,"^pane:(%d+)$"))
	if requested then
	 -- A native sidebar block already moved its own highlight, so its click can repaint
	 -- on the next tick; a canvas has no local flip and needs the paint now.
	 local later = ev.pane ~= nil and not is_canvas[ev.pane]
	 if navigate(cx,requested,later) then
	  -- Selecting a parent card must leave any child previously focused inside
	  -- that same OMP pane. Child-card navigation deliberately bypasses this.
	  local surface=cx.session:surface(requested,{root="dock",nodes=300})
	  local event=subagents.parent_event(surface)
	  if event then cx.session:event(requested,event) end
	 end
	 return true
	end
	local focused=cx.session:focused()
	if focused and owned[focused] and selected_content and cx.session:tab_of(selected_content)==cx.session:tab_of(focused) then cx.layout:focus(selected_content) end
	local copy_pane=tonumber(string.match(ev.act,"^copy%-cwd:(%d+)$"))
	if copy_pane then
		local pane=cx.session:pane(copy_pane)
		local path=pane and pane.cwd
		for _,agent in cx.agents:list() do if agent.pane==copy_pane then path=agent.cwd; break end end
		if type(path)=="string" and path~="" then cx:copy(path); cx:toast("success","Working directory copied") end
		return true
	end
	if ev.act=="shortcuts" then shortcut_guide(cx);return true end
	local close_tab=tonumber(string.match(ev.act,"^close%-tab:(%d+)$"))
	if close_tab then
		close_tab_row(cx,close_tab)
		return true
	end
	local close_agent=tonumber(string.match(ev.act,"^close%-agent:(%d+)$"))
	if close_agent then
		local tab=cx.session:tab_of(close_agent)
		if tab then close_tab_row(cx,tab) else cx:toast("info","Agent is no longer open"); refresh(cx) end
		return true
	end
	if ev.act == "keep-focus" then return true end
	if ev.act == "restore" then restore(cx); return true end
	local close_workspace=tonumber(string.match(ev.act,"^close%-workspace:(%d+)$"))
	if close_workspace then
		for _,session in cx.session:sessions() do
			if session.id==close_workspace then
				local count=#session.tabs
				local function close(later)
					if not use_host(later,host_of(later,"sessions",close_workspace)) then return end
					later.sessions:close(close_workspace)
					-- A workspace the user closed on purpose must not come back as a restore offer; a crash
					-- or reset never reaches here, so the banner still appears for those.
					local saved = tern.kv.get("tree_history")
					if type(saved) == "table" then
						tern.kv.set("tree_history", launchers.history.forget(saved,
							{{name=session.name, path=project_paths[string.format("%.0f",close_workspace)]}}))
					end
					launchers.history.invalidate_plan()
					launchers.history_plan = nil
					workspace_expanded[tostring(close_workspace)]=nil
					tern.kv.set("workspace_expanded",workspace_expanded)
					if selected_workspace==close_workspace then selected_workspace=nil end
					if workspace_lift==tostring(close_workspace) then workspace_lift=nil end
					refresh(later)
				end
				if count==0 then close(cx)
				else
					-- Closing ends every program in the workspace, so ask first.
					cx:pick({items={
						{label="Close " .. session.name,detail=tostring(count) .. (if count==1 then " tab" else " tabs") .. " · ends their programs",icon="x",key="close"},
						{label="Cancel",key="cancel"},
					},placeholder="Close workspace?",action="select"}):next(function(item,err,later)
						if err or not item or not later or item.key~="close" then return end
						close(later)
					end)
				end
				break
			end
		end
		return true
	end
	local function workspace_name(id)
		for _,session in cx.session:sessions() do if tostring(session.id)==id then return session.name end end
		return nil
	end
	local function move_workspace(target)
		force_until=tern.now()+2000
		local moved=workspace_order_mod.move(workspace_view or {},workspace_lift,target)
		if moved then
			workspace_order=moved
			tern.kv.set("workspace_order",workspace_order)
			cx:toast("success","Workspace moved",workspace_name(target))
		end
		workspace_lift=nil
		refresh(cx)
	end
	local lift=string.match(ev.act,"^lift%-workspace:(%d+)$")
	if lift then
		force_until=tern.now()+2000
		workspace_lift = if workspace_lift == lift then nil else lift
		if workspace_lift then cx:toast("info","Workspace picked up","Click a workspace to move it there; click it again to cancel.") end
		refresh(cx)
		return true
	end
	local drop_target=string.match(ev.act,"^drop%-workspace:(%d+)$")
	if drop_target then
		if workspace_lift then move_workspace(drop_target) else refresh(cx) end
		return true
	end
	local add_project_tab=tonumber(string.match(ev.act,"^new%-workspace%-tab:(%d+)$"))
	if add_project_tab then
		local path=project_paths[string.format("%.0f",add_project_tab)]
		local found=false
		for _,session in cx.session:sessions() do if session.id==add_project_tab then found=true; break end end
		if not found then return true end
		if not path then
			local tab_ids={}
			for _,t in cx.session:tabs() do if t.session==add_project_tab then tab_ids[t.id]=true end end
			for _,pane in cx.session:panes() do
				if tab_ids[pane.tab] and pane.block~="switchboard.sidebar" and type(pane.cwd)=="string" and paths.is_absolute(pane.cwd) then path=pane.cwd; break end
			end
		end
		if path and paths.is_absolute(path) then
			new_project_tab(cx,add_project_tab,path)
		else
			-- No known folder yet (empty project): prompt once using the existing new_tab override flow.
			selected_workspace=add_project_tab
			cx:action("new_tab")
		end
		refresh(cx)
		return true
	end
	local project=tonumber(string.match(ev.act,"^select%-workspace:(%d+)$"))
	if project then
		if workspace_lift then
			if workspace_lift==tostring(project) then workspace_lift=nil; refresh(cx) else move_workspace(tostring(project)) end
			return true
		end
		for _,session in cx.session:sessions() do
			if session.id==project then
				if not use_host(cx,host_of(cx,"sessions",project)) then return true end
				selected_workspace=project
				workspace_expanded[tostring(project)]=true
				refresh(cx)
				cx:toast("info",session.name,"Project selected · ⌘T to open a tab")
				break
			end
		end
		return true
	end
	local workspace = string.match(ev.act,"^fold%-workspace:(.+)$")
	if workspace then
		-- A row keeps its normal click action; while a workspace is picked up, that
		-- click drops it. The block tree need not swap every row's action in time.
		if workspace_lift then
			if workspace_lift==workspace then workspace_lift=nil; refresh(cx) else move_workspace(workspace) end
			return true
		end
		local expanded = workspace_expanded[workspace]
		if expanded == nil then
			for _, s in cx.session:sessions() do if tostring(s.id) == workspace then expanded = s.current; break end end
		end
		if not expanded and not use_host(cx,host_of(cx,"sessions",tonumber(workspace))) then return true end
		workspace_expanded[workspace] = not expanded
		tern.kv.set("workspace_expanded",workspace_expanded)
		refresh(cx)
		return true
	end
	if ev.act == "restore-tree" then launchers.restore_tree(cx); return true end
	if ev.act == "discard-restore" then
		-- Forgets the projects this banner offers, so closing it means it stays closed.
		local plan = launchers.history_plan
		local saved = tern.kv.get("tree_history")
		if type(saved) == "table" then
			tern.kv.set("tree_history", launchers.history.forget(saved, plan and plan.projects))
		end
		launchers.history.invalidate_plan()
		launchers.history_plan = nil
		refresh(cx)
		cx:toast("success","Saved tree discarded")
		return true
	end
	if ev.act == "update" then cx:action("restart_to_update"); return true end
	if ev.act == "inbox" then cx:action("inbox"); return true end
	if ev.act == "clear-history" then
		-- Forgets closed agents only, but pins survive: clear the unpinned records and keep the pins.
		local history=tern.kv.get("agent_history") or agent_history
		local kept={}
		for _,entry in history do if entry.pinned then table.insert(kept,entry) end end
		agent_history=kept
		tern.kv.set("agent_history",agent_history)
		refresh(cx)
		return true
	end
	if ev.act == "settings" then settings_menu(cx); return true end
	if ev.act == "search-agents" then ext.open_search(cx,"agents"); return true end
	if ev.act == "search-workspaces" then ext.open_search(cx,"workspaces"); return true end
	if ev.act == "sidebar-width" then sidebar_width_menu(cx); return true end
	if ev.act == "switch-host" then
		local items = {}
		for _, host in cx.hosts:list() do
			table.insert(items,{label=host.name,detail=(if host.kind == "local" then "This Mac" else host.address or "Remote") .. " · " .. (if ext.host_info.reachable(host) then (ext.host_info.rtt(host) or "connected") else ext.host_info.reason(host)),
				current=host.current,host=host.id,connected=ext.host_info.reachable(host),reason=ext.host_info.reason(host)})
		end
		if #items > 0 then
			cx:pick({items=items,placeholder="Switch Tern host · running tasks stay on their host",action="switch"}):next(function(item,err,nextCx)
				if err or not item or not nextCx then return end
				if not item.connected then nextCx:toast("info","Host is not connected",item.reason or "Reconnect or verify this host in Tern’s host controls."); return end
				nextCx.hosts:switch(item.host)
				refresh(nextCx)
			end)
		end
		return true
	end
	local picked_host = if type(ev.act) == "string" then string.match(ev.act,"^host%-pick:(%d+)$") else nil
	if picked_host then
		for _, host in cx.hosts:list() do
			if tostring(host.id) == picked_host then
				if not ext.host_info.reachable(host) then cx:toast("info",tostring(host.name) .. " is not connected",ext.host_info.reason(host))
				elseif not host.current then cx.hosts:switch(host.id); refresh(cx) end
				break
			end
		end
		return true
	end
	if ev.act == "usage" then
		read_usage(cx,true)
		local items = {}
		for _, q in quotas do
			table.insert(items,{label=q.provider .. " · " .. q.label .. " · " .. (if q.stale then "Updating…" else math.floor(q.remaining*100+0.5) .. "% left"),detail=usage.reset_countdown(q.reset_at,quota_epoch and (quota_epoch+tern.now()-quota_epoch_at)) or "Reset time not reported"})
		end
		if #items > 0 then cx:pick({items=items,placeholder="OMP provider limits · remaining quota"}) end
		return true
	end
	if ev.act == "edit-shortcuts" then
		local items = {}
		for i, item in shortcuts do
			table.insert(items, {label="Remove " .. item.label,group="Your shortcuts",remove=i})
		end
		for _, action in cx.actions:list() do
			-- Native Tern blocks first: task manager, board, git, browser, databases, notebooks, …
			local native = not action.plugin and launchers.native_by_id(action.id)
			if native and action.available then
				table.insert(items, {label=native.label, group="Tern blocks", shortcut={label=native.label,icon=native.icon,action=action.id}})
			elseif action.plugin and action.plugin ~= PLUGIN_ID and action.available then
				table.insert(items, {label=action.label, group=action.group, shortcut={label=action.label,icon="plug",action=action.id}})
			end
		end
		for _, block in launchers.plugin_blocks(cx, tern.now()) do
			table.insert(items,{label=block.label, group="Plugin blocks",shortcut={label=block.label,icon=block.icon,block=block.kind}})
		end
		cx:pick({items=items,placeholder="Add a shortcut, or remove one"}):next(function(item, _, nextCx)
			if not item then return end
			if item.remove then table.remove(shortcuts,item.remove)
			else
				for _, s in shortcuts do
					if s.action == item.shortcut.action and s.block == item.shortcut.block then return end
				end
				table.insert(shortcuts,item.shortcut)
			end
			tern.kv.set("shortcuts",shortcuts)
			refresh(nextCx)
		end)
		return true
	end
	local native_launch = string.match(ev.act,"^launch%-native:([%w_%-]+)$")
	if native_launch then
		local entry = launchers.native_by_id(native_launch)
		-- A second tile replaces the overlay: put the previous covered pane back before choosing the next target.
		if launchers.overlay_pane() then launchers.finish(cx) end
		local over = entry and focus_content()
		if not over then return true end
		if entry.glimpse then
			-- Git has a real centered glimpse; the pane id picks the repository of the focused content.
			local ok, opened = pcall(function() return cx.git:open(over, {how = "glimpse"}) end)
			if ok then
				opened:next(function(_, err, nextCx) if err and nextCx then nextCx:toast("info", "No git repository here", tostring(err)) end end)
			else
				run_action(entry.action, entry.label)
			end
		else
			-- Everything else opens as a split; the module floats it and styles it into a centered window.
			launchers.begin(cx, entry, over, owned, function() return run_action(entry.action, entry.label) end)
		end
		return true
	end
	local block_launch = string.match(ev.act,"^launch%-block:([%w_.%-]+)$")
	if block_launch then
		if focus_content() then
			local pane = cx:new_block(block_launch, {}, "glimpse")
			if not pane then cx:toast("info", "Enable that plugin in Tern Settings → Plugins") end
		end
		return true
	end
	local launch = tonumber(string.match(ev.act,"^launch:(%d+)$"))
	if launch then
		local shortcut = shortcuts[launch]
		if not shortcut then return true end
		if not focus_content() then return true end
		if shortcut.block then
			local pane = cx:new_block(shortcut.block,{},"glimpse")
			if not pane then cx:toast("info", "Enable " .. shortcut.label .. " in Tern Settings → Plugins") end
		else
			run_action(shortcut.action, shortcut.label)
		end
		return true
	end
	local unpark_pane, unpark_project = string.match(ev.act,"^unpark:(%d+):(%d+)$")
	if unpark_pane then
		local pane,project = tonumber(unpark_pane),tonumber(unpark_project)
		if not cx.session:pane(pane) then cx:toast("info","Block is gone"); refresh(cx); return true end
		if not use_host(cx,host_of(cx,"panes",pane)) then return true end
		local function deal(nextCx)
			if not nextCx or not nextCx.session:pane(pane) then return end
			pcall(nextCx.layout.unpark,nextCx.layout,pane,{focus=true})
			refresh(nextCx)
		end
		if project and cx.sessions:current().id ~= project then
			-- The session switch applies on the next frame; unparking before it would deal into the wrong tab.
			pcall(cx.sessions.switch,cx.sessions,project)
			tern.timer(0,function(nextCx) if nextCx then deal(nextCx) end end)
		else deal(cx) end
		return true
	end
	if ev.act == "new-workspace" then
		local host = cx.hosts:current()
		local function create(path,nextCx)
			if type(path) ~= "string" or path == "" then return end
			if not paths.is_absolute(path) then nextCx:toast("error","Use an absolute folder path"); return end
			if nextCx.hosts:current().id ~= host.id then nextCx:toast("info","Project not added","Switch back to " .. host.name .. " before choosing its folder."); return end
			local created=launchers.session_id(nextCx.sessions:create({name=paths.basename(path),cwd=path}))
			if created then project_paths[string.format("%.0f",created)]=path;tern.kv.set("project_paths",project_paths) end
			refresh(nextCx)
		end
		if tern.runtime.os == "macos" and host.kind == "local" then
			tern.process.run({"/usr/bin/osascript","-e",'POSIX path of (choose folder with prompt "Choose a project folder for Switchboard")'},
				{timeout_ms=600000},function(result,nextCx)
					if result.status == 0 and nextCx then create(string.gsub(result.stdout,"[\r\n]+$",""),nextCx)
					elseif nextCx and not string.find(result.stderr or "","%-128") then nextCx:toast("error","Folder chooser unavailable",result.stderr) end
				end)
		else
			cx:prompt({placeholder="Project folder on " .. host.name .. " — absolute path"}):next(function(path,err,nextCx)
				if not err and nextCx then create(path,nextCx) end
			end)
		end
		return true
	end

	local session = tonumber(string.match(ev.act, "^session:(%d+)$"))
	if not session then return false end
	if use_host(cx,host_of(cx,"sessions",session)) then cx.sessions:switch(session) end
	refresh(cx)
	return true
end
tern.on("canvas_action", sidebar_action)
sidebar_route=function(link,cx)
 local kind,encoded=string.match(link.url,"^switchboard://sidebar/(%a+)/([%w_%-=]+)$")
 if not kind then return {handled=true} end
 local ok,payload=pcall(function() return tern.json.decode(tern.base64.decode(encoded)) end)
 if not ok or type(payload)~="table" or payload.pane~=link.pane then return {handled=true} end
 local info=cx.session:pane(payload.pane)
 if not info or info.block~="switchboard.sidebar" then return {handled=true} end
 if kind=="resize" then
  local sizes=section_sizes.normalize(payload.sizes)
  if sizes then
   tern.kv.set("section_sizes",sizes)
   refresh(cx)
  end
 elseif kind=="action" and type(payload.event)=="table" and type(payload.event.act)=="string" then
  local ev=payload.event
  ev.owner=PLUGIN_ID; ev.pane=payload.pane
  sidebar_action(ev,cx)
 end
 return {handled=true}
end

tern.on("window_start", function(cx)
	keep_projects_in(cx)
	force_until = tern.now() + 3000
	probe_fullscreen(cx, true)
	-- A registered hook keeps the timer handle reachable across Lua collection.
	if clock or activity_clock then refresh(cx) end
end)
local notified_at = {}
-- macOS notifications are for when Tern is in the background; the frontmost app is read with
-- lsappinfo (no permission prompt). Heuristic terminal agents pass a long cooldown because their
-- state is inferred from screen changes and can flip often.
local function notify_agent(cx, pane, reason, cooldown)
	if not enabled or tern.runtime.os ~= "macos" then return end
	local now = tern.now()
	local key = tostring(pane) .. ":" .. reason
	if notified_at[key] and now - notified_at[key] < (cooldown or 10000) then return end
	notified_at[key] = now
	local info = cx.session:pane(pane)
	local name = (info and info.title) or "Agent"
	local function escape(text)
		text = string.gsub(text, "\\", "\\\\")
		text = string.gsub(text, '"', '\\"')
		return text
	end
	local script = string.format('display notification "%s" with title "Switchboard" subtitle "%s"', escape(reason), escape(name))
	pcall(tern.process.run, {"/bin/sh", "-c", '/usr/bin/lsappinfo info -only bundleid "$(/usr/bin/lsappinfo front)"'}, {timeout_ms = 2000}, function(result)
		-- Fail open: if the lookup breaks, a notification beats silence.
		if result and result.status == 0 and string.find(result.stdout or "", "stencil.tern", 1, true) then return end
		pcall(tern.process.run, {"/usr/bin/osascript", "-e", script}, {timeout_ms = 3000}, function() end)
	end)
end

for _, event in {"focus", "pane_created", "pane_closed", "tab_created", "tab_closed", "agent_state", "agent_finished", "title", "cwd", "session_ended"} do
	tern.on(event, function(ev, cx)
		if event=="pane_created" then launchers.created(cx,owned)
		elseif event=="pane_closed" then launchers.closed(cx,ev.pane) end
		if event=="tab_closed" and next(closed_tabs_to_check)~=nil then
			if jump_clock then jump_clock:cancel();jump_clock=nil end
			if close_check then close_check:cancel();close_check=nil end
			enabled=true
			jump_after_close(cx)
		end
		if event=="agent_finished" then
			if ev.result == "done" or ev.result == "failed" then
				notify_agent(cx, ev.pane, if ev.result == "done" then "Finished" else "Failed")
			end
			completed_signals[ev.pane]=if ev.result=="done" or ev.result=="failed" then "idle" else "exited"
			status_reads[ev.pane]=nil
		elseif event=="agent_state" then
			if ev.new == "waiting_input" and ev.old ~= "waiting_input" then
				notify_agent(cx, ev.pane, "Needs your input")
			end
			completed_signals[ev.pane]=nil
			status_reads[ev.pane]=nil
		end
		if event == "focus" and cx.session:focused() ~= ev.pane then return end
		-- Any focus on a content pane becomes the highlight, even when an earlier
		-- navigation intent never landed; a stuck intent must not freeze the selection.
		-- The centered overlay is transient: it must not become the tab's representative pane or the sidebar highlight.
		if event == "focus" and not owned[ev.pane] and launchers.overlay_pane()~=ev.pane then
			if reveal_intent and reveal_intent~=ev.pane then reveal_intent=nil end
			selected_content=ev.pane
			local tab=ev.tab or cx.session:tab_of(ev.pane)
			if tab then focused_by_tab[tab]=ev.pane end
		end

		if event == "pane_closed" then
			local agent_tab=if ext.closing[ev.pane] then nil else known_agent_tabs[ev.pane]
			known_agent_tabs[ev.pane]=nil
			ext.closing[ev.pane]=nil
			if agent_tab and (enabled or close_check~=nil) then
				closed_tabs_to_check[agent_tab]=true
				if jump_clock then jump_clock:cancel() end
				jump_clock=tern.timer(0,function(nextCx)jump_clock=nil;if nextCx then jump_after_close(nextCx) end end)
				local content=false
				for _,pane in cx.session:panes() do
					if pane.pane~=ev.pane and pane.tab==agent_tab and not owned[pane.pane] then content=true;break end
				end
				if not content then
					if jump_clock then jump_clock:cancel();jump_clock=nil end
					jump_after_close(cx)
				end
			end
			local closed_tab
			for tab,pane in pending do if pane==ev.pane then closed_tab=tab; break end end
			for tab, pane in pending do
				if pane == ev.pane then pending[tab] = nil; forget_pane(pane); is_canvas[pane]=nil end
			end
			if closed_tab and closing_empty_tabs[closed_tab] then
				closing_empty_tabs[closed_tab]=nil
			elseif closed_tab and enabled then
				close_check=tern.timer(100,function(nextCx)
					close_check=nil
					if not nextCx then return end
					local survives=false
					for _,tab in nextCx.session:tabs() do if tab.id==closed_tab then survives=true; break end end
					if survives and not closing_native_tabs[closed_tab] and not closed_tabs_to_check[closed_tab] then restore(nextCx)
					else
						closing_native_tabs[closed_tab]=nil
						enabled=true; closed_tabs_to_check[closed_tab]=true;jump_after_close(nextCx);refresh(nextCx)
					end
				end)
			end
		end
		-- Focus moves are user actions: repaint the highlight at once. A focus event fired
		-- inside navigate()/place() sees changing=true; schedule one after the operation,
		-- skipping it when that operation already repainted.
		if event == "focus" and enabled and ready then
			if changing then
				tern.timer(0, function(nextCx)
					if not nextCx or changing or not enabled or not ready then return end
					local infos = last_infos
					if not infos or screen_key(nextCx, infos) ~= rendered_key then present_now(nextCx) end
				end)
			else
				present_now(cx)
			end
		end
		-- A paused timer hook never runs the dirty-flag poll, so new tabs and agents would stay
		-- invisible until the next click: repaint from the event itself, at most twice a second.
		if timer_paused and enabled and ready and not changing and tern.now()-rendered_at>500 then refresh(cx) end
		-- Keep the timer handle rooted in a recurring registered hook.
		if clock then refresh_due = true end
	end)
end
-- Events only mark a refresh pending. A dirty window refreshes at most every 2 s; an unchanged one
-- repaints on the slow heartbeat, which is all time-based text and cross-window sync need.
local function refresh_if_due(cx)
	local now = tern.now()
	if not refresh_due then
		if now-refresh_at<10000 then return end
	elseif now-refresh_at<2000 then return end
	refresh_due, refresh_at = false, now
	background_refresh(cx)
end
-- A paused timer hook skips every poll. On resume the next poll refreshes once, so the sidebar catches
-- up; setting refresh_at spreads that catch-up over the normal 2 s dirty gate instead of stacking every
-- timer at once, which used to trip the budget again.
tern.on("budget", function(ev)
	if ev.hook ~= "timer" then return end
	timer_paused = ev.state == "paused"
	-- The tripping callback dies before its own lap logs; name the step it was in.
	if ev.state == "paused" then tern.log.warn("switchboard: timer budget trip in " .. tostring(terminal_scan.step)) end
	if ev.state == "resumed" then refresh_at = tern.now(); refresh_due = true end
end)

-- Closes agent tabs that have sat idle past the user's limit. The tab is closed the way close_last_pane does it,
-- without moving focus; its agent stays in Closed (and Search) to resume. Runs at most once a minute.
function ext.tick(cx)
	local now=tern.now()
	if now-ext.at<60000 then return end
	ext.at=now
	local wall=os.time()*1000
	local focus=cx.session:focused()
	local focus_tab=focus and cx.session:tab_of(focus)
	local content_panes={}
	for _,pane in cx.session:panes() do
		if not owned[pane.pane] and pane.tab~=nil then content_panes[pane.tab]=(content_panes[pane.tab] or 0)+1 end
	end
	local agents={}
	for _,agent in visible_agents do
		local mapping=pane_sessions[tostring(agent.pane)]
		local key=if mapping and mapping.session and (mapping.cwd or "")==(agent.cwd or "") then mapping.session else "pane:" .. string.format("%.0f",agent.pane)
		local tab=cx.session:tab_of(agent.pane)
		-- Only a tab holding this one agent plus its sidebar closes safely; remote hosts and overlays are left alone.
		local safe=tab~=nil and tab~=focus_tab and content_panes[tab]==1 and pending[tab]~=nil
			and not (agent.host and agent.host.kind~="local") and not launchers.is_overlay(cx,agent.pane)
		table.insert(agents,{key=key,pane=agent.pane,state=agent.state,pinned=agent.pinned==true,synthetic=agent.synthetic==true,protected=not safe})
	end
	if ext.autoclose.observe(ext.last_active,agents,focus,wall) then tern.kv.set("agent_last_active",ext.last_active) end
	local closed=0
	for _,pane in ext.autoclose.due(ext.last_active,agents,wall,ext.autoclose.hours(sidebar_settings)) do
		local tab=cx.session:tab_of(pane)
		local sidebar=tab and pending[tab]
		if sidebar then
			ext.closing[pane]=true
			closing_empty_tabs[tab]=true
			changing=true
			pcall(cx.layout.close,cx.layout,pane)
			pcall(cx.layout.close,cx.layout,sidebar)
			changing=false
			closed+=1
		end
	end
	if closed>0 then
		refresh_due=true
		cx:toast("info","Closed " .. tostring(closed) .. " idle agent tab" .. (if closed==1 then "" else "s"),
			"Idle for " .. ext.autoclose.describe(ext.autoclose.hours(sidebar_settings)) .. " · reopen from Closed or Search")
	end
end

local function poll(cx)
 clock = tern.timer(1500, poll)
 terminal_scan.step = "poll"
 local t = tern.now()
 -- Re-assert the layout sheet occasionally, not every tick: a style write on an unchanged
 -- sheet recalculates the whole window.
 if enabled then apply_navigation(false) end
	ready = true
	if cx and not enabled then
		discover(cx)
		if next(owned)~=nil then enabled=true;tern.kv.set("enabled",true) end
	end
	launchers.sync(cx)
	local previous_update=update_ready
	read_update()
	if update_ready~=previous_update then refresh_due=true end
	t = lap("poll prelude", t)
	if cx and enabled then
		if tern.now() - keep_projects_at >= 30000 then keep_projects_in(cx) end
		pcall(ext.sample_width,cx)
		local focus=cx.session:focused()
		local tab=focus and cx.session:tab_of(focus)
		local content=false
		if focus and owned[focus] and tab then
			for _,pane in cx.session:panes() do if pane.tab==tab and not owned[pane.pane] then content=true;break end end
			t = lap("poll pane scan", t)
			if not content then closed_tabs_to_check[tab]=true;jump_after_close(cx) else refresh_if_due(cx) end
		else refresh_if_due(cx) end
		t = lap("poll refresh", t)
		read_usage(cx)
		t = lap("read_usage", t)
		ext.tick(cx)
		t = lap("auto_close", t)
		scan_terminals()
		t = lap("scan_terminals", t)
		-- Its own tick: a 5000-node surface read takes 40-48 ms, so stacked on the poll's other steps it tripped the
		-- 50 ms timer budget and paused the plugin for 5 s.
		tern.timer(0, function(readCx)
			if not readCx or not enabled then return end
			terminal_scan.step = "read_native_subagents"
			local from = tern.now()
			read_native_subagents(readCx)
			lap("read_native_subagents", from)
		end)
	end
end
local function activity_gap()
	for _, record in activity do
		if record.read_at == -math.huge then return 300 end
		-- A working or waiting agent still refreshes every few seconds; an idle board polls slower.
		-- Each transcript read becomes a big Lua table, so this rate also bounds the GC pressure.
		if record.state == "working" or record.state == "waiting_input" then return 3000 end
	end
	return 5000
end
local function poll_activity(cx)
	if cx and enabled then
		terminal_scan.step = "poll_activity"
		local t=tern.now()
		local infos=all_infos(cx)
		t=lap("activity all_infos",t)
		read_terminal_screens(cx, infos)
		t=lap("read_terminal_screens",t)
		sample(cx, infos, false)
		lap("activity sample",t)
		-- Transcript reads run on a tick of their own, so one callback never does two of them.
		tern.timer(0, function(readCx)
			if not readCx then return end
			local from=tern.now()
			terminal_scan.step = "transcript sample"
			sample(readCx, infos, true)
			lap("transcript sample",from)
			-- First sight has no snapshot yet: its extra read gets a tick of its own.
			for _, record in activity do
				if record.read_at == -math.huge then
					tern.timer(0, function(nextCx)
						if nextCx then terminal_scan.step = "first transcript sample"; sample(nextCx, infos, true) end
					end)
					break
				end
			end
		end)
		for _, n in terminal_notices do notify_agent(cx, n.pane, n.reason, 120000) end
		terminal_notices = {}
	end
	activity_clock=tern.timer(activity_gap(),poll_activity)
end
activity_clock=tern.timer(300,poll_activity)
clock = tern.timer(200, poll)
