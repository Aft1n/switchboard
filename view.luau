local arc = require("./arc")
local progress = require("./progress")
local usage = require("./usage")
local section_sizes = require("./section_sizes")
local project_colors = require("./project_colors")
local terminal_agents = require("./terminal_agents")
local host_info = require("./hosts")
local paths = require("./paths")
local M = {}
-- Tern icons standing in for omp's per-tool glyphs; unknown tools keep the status mark.
local TOOL_ICONS = {
	bash="terminal", read="file", write="file-plus", edit="pen", glob="folder-open", find="search",
	grep="search", ast_grep="search", ast_edit="wand", web_search="globe", fetch="globe", browser="globe",
	todo="list-checks", task="users", wait="timer", lsp="code", eval="code", github="branch",
}

-- Parked panes show their kind's icon and Tern's own name for that kind.
local PARK_KIND_LABELS = {
	procs="Task manager", board="Board", git="Git", browser="Browser", screen="Screen",
	notebook="Notebook", database="Database", profile="Profile", plugin="Plugin", file="File",
	terminal="Terminal", agent="Agent", carly="Carly", canvas="Canvas",
}
local PARK_ICONS = {
	procs="list-checks", board="list-checks", git="branch", browser="globe", screen="globe",
	notebook="file", database="database", profile="sparkle", plugin="plug", file="file",
	terminal="terminal", agent="terminal", carly="sparkle", canvas="sparkle",
}
-- Vertical rhythm per spacing level (0 tight .. 3 roomy), in px:
-- section gap, brand h, heading top/bottom, list gap, workspace row, tab row, agents section top,
-- card list gap, card inner gap, card extra vertical pad, activity top, footer top, pin board top.
local SPACING = {
	[0] = {4, 21, 1, 3, 1, 22, 20, 3, 4, 2, 0, 2, 2, 30},
	{5, 23, 2, 4, 2, 25, 22, 5, 5, 3, 1, 3, 3, 34},
	{6, 25, 3, 5, 2, 28, 24, 6, 5, 3, 2, 4, 4, 37},
	{7, 25, 3, 6, 3, 32, 27, 6, 6, 4, 2, 6, 4, 38},
}
local SPACING_VARS = {"gap", "brand-h", "h-pt", "h-pb", "list-gap", "row", "tab", "sec-pt", "agents-gap", "card-gap", false, "act", "foot", "board-top"}
local function spacing_vars(level)
	local out = {}
	for i, name in SPACING_VARS do
		if name then out[#out + 1] = "--sb-" .. name .. ":" .. tostring(SPACING[level][i]) .. "px;" end
	end
	return table.concat(out)
end
local LABELS = {working="Running", waiting_input="Needs input", idle="Idle", done="New result", unreachable="Unreachable"}
local STATE_ICONS = {waiting_input="bell", idle="minus", done="sparkle", failed="error", closed="box"}
local function state_icon(state, finished)
	if state == "idle" and finished then return "check" end
	return STATE_ICONS[state] or "minus"
end
local PROVIDER_NAMES = {["openai-codex"]="Codex", anthropic="Claude", ["google-antigravity"]="Gemini", commandcode="Command"}
local PROVIDER_LOGOS = {anthropic="provider-anthropic", ["openai-codex"]="provider-openai", ["google-antigravity"]="provider-google"}
local ACTIVITY_LABELS = {loading="Loading activity…", unavailable="Activity unavailable", unreported="Activity not reported", no_tools="No tool steps yet", working="Working…", terminal="Terminal agent"}
local SUBAGENT_STATES = {working=true, waiting_input=true, idle=true, done=true, failed=true, closed=true}
local encoded_cache, encoded_count = {}, 0
-- Unreserved URI characters pass through; the rest become %XX. Bounded memo: the quota SVG repeats the same characters every tick.
local function percent_encode(value)
	local key = tostring(value)
	local hit = encoded_cache[key]
	if hit then return hit end
	local out = string.gsub(key, "[^%w%-._~]", function(char) return string.format("%%%02X", string.byte(char)) end)
	if encoded_count >= 128 then encoded_cache, encoded_count = {}, 0 end
	encoded_cache[key] = out
	encoded_count += 1
	return out
end

-- Subtree signatures. @SEP is a control character: transcript labels are single-line,
-- and a collision here would only keep one stale card until some other input changes.
local SEP = "\30"
local function join(...)
	local n = select("#", ...)
	local out = table.create(n)
	for i = 1, n do out[i] = tostring(select(i, ...)) end
	return table.concat(out, SEP)
end

-- The miniature layout: pane ids plus each split's direction and ratio.
local function layout_key(tree)
	if type(tree) ~= "table" then return "-" end
	if tree.pane then return tostring(tree.pane) end
	return tostring(tree.split) .. tostring(tree.ratio) .. "[" .. layout_key(tree[1]) .. "|" .. layout_key(tree[2]) .. "]"
end

-- The last steps and the visible todo, exactly what the card prints.
local function progress_key(p)
	if type(p) ~= "table" then return "-" end
	local todo = p.todo
	local out = {tostring(todo and todo.done), tostring(todo and todo.total)}
	for _, step in p.steps or {} do
		out[#out + 1] = join(step.label, step.tool, step.status)
	end
	return table.concat(out, SEP)
end

local function latest_key(value)
	if type(value) == "table" then return join(value.label, value.text, value.summary) end
	return value
end

local function subagents_key(rows)
	local out = {}
	for _, child in rows or {} do
		out[#out + 1] = join(
			child.id, child.title, child.name, child.state, child.model, child.pane,
			latest_key(child.error or child.latest_step or child.step or child.summary or child.result)
		)
	end
	return table.concat(out, SEP)
end

-- Slot keys in build order, so the shell memo notices a card that appeared, vanished or moved.
local slot_order = {}
-- The last whole tree per cache, reused while no card rebuilt and no shell input changed.
local root_memos = setmetatable({}, {__mode = "k"})

local function cached(cache, key, signature, build)
	slot_order[#slot_order + 1] = key
	local node = if cache then cache.get(key, signature, build) else build()
	-- The slot key is the node key: the sidebar block patches a card in place by it. Quota
	-- clusters are plain tables, not nodes, and cannot be patched.
	if type(node.p) == "table" then node.p.key = key end
	return node
end

function M.render(ui, data, focused, cache)
	slot_order = {}
	local settings = data.sidebar_settings or {}
	local show_closed = settings.closed ~= false
	local show_steps = settings.steps ~= false
	local show_hosts = settings.hosts ~= false
	local show_quotas = settings.quotas ~= false
	local show_status = settings.card_status ~= false
	local show_state_text = settings.card_state_text ~= false
	local show_project = settings.card_project ~= false
	local show_model = settings.card_model ~= false
	local show_isolation = settings.card_isolation ~= false
	local show_todo = settings.card_todo ~= false
	local show_tab_meta = settings.tab_meta ~= false
	local show_subagents = settings.subagents ~= false
	local show_launchers = settings.launchers ~= false
	local show_brand = settings.brand ~= false
	local padding = math.max(0, math.min(12, math.floor(tonumber(settings.padding) or 5)))
	local spacing = math.max(0, math.min(3, math.floor(tonumber(settings.spacing) or 2)))
	local top_pad = if data.fullscreen == true then 4 else 7
	local brand_left = if data.fullscreen == true then 9 elseif data.os == "macos" then 63 else 9
	local high_contrast = settings.high_contrast == true
	local root_class = "switchboard" .. (if data.fullscreen == true then " cp-fullscreen" else " cp-windowed") .. (if high_contrast then " cp-hc" else "")
	local function el(tag, class, children, text, action)
		return ui.el(tag, {class=if class == "switchboard" then root_class .. " cp-live-" .. (if data.sidebar_pane then string.format("%.0f",data.sidebar_pane) else "preview") else class, text=text, key=if action then string.gsub(action,":","-") else nil,
			attrs=if action == "new-workspace" then {["aria-label"]="Create workspace", title="Create workspace"} elseif class == "switchboard" then {["data-switchboard-host"]=tostring(data.sidebar_host or "preview"),["data-switchboard-pane"]=tostring(data.sidebar_pane or "preview")} else nil,
			actions=if action then {click=action} else nil}, children)
	end
	local function text(class, value) return el("span", class, nil, value) end
	local function project_text(name, base)
		name = name or ""
		local color = (data.project_colors or {})[name]
		local color_class = project_colors.class(color)
		return text(base .. (if color_class then " " .. color_class else ""), name)
	end
	local function icon(name, class)
		return el("span", class, {ui.node("icon", {name=name})})
	end
	local function keyed(node, key)
		node.p.key = key
		return node
	end
	-- A pin's stable handle: its session, else first sight + pane. The window parses the same format.
	local function pin_ref(entry, index)
		local session = entry.session
		if type(session) == "string" and session ~= "" then return "s:" .. session end
		return "a:" .. string.format("%.0f", entry.at or index) .. ":" .. string.format("%.0f", entry.pane or 0)
	end
	-- Tern's own brand icons mark non-omp harnesses; omp rows keep the glyph in their title.
	local function harness_mark(key)
		local name = terminal_agents.ICONS[key]
		if name then return icon(name, "cp-harness") end
		local mono = terminal_agents.MONOGRAMS[key]
		if mono then return text("cp-harness cp-harness-mono", mono) end
		return icon("sparkle", "cp-harness")
	end
	local function miniature(tree, share)
		if tree.pane then
			return ui.el("div", {class="cp-mini-leaf" .. (if tree.pane == focused then " cp-mini-focused" else ""),grow=share,key=tostring(tree.pane)})
		end
		return ui.el("div", {class="cp-mini-box " .. (if tree.split == "down" then "cp-mini-col" else "cp-mini-row"),grow=share}, {
			miniature(tree[1],tree.ratio),miniature(tree[2],1-tree.ratio),
		})
	end
	local projects = {}
	local parked = data.parked or {}
	local park_cards, park_sheets = {}, {}
	local lift_id = data.workspace_lift
	local lift_name
	for _, item in data.projects do
		if tostring(item.id) == lift_id then lift_name = item.name; break end
	end
	-- Workspaces: the current host's first, then each other host's under a heading ("all hosts",
	-- on by default); off, they follow the host chip. Agents stay unified across hosts.
	local show_all_hosts = settings.all_hosts ~= false
	local current_gid = data.host and data.host.id
	local function group_of(p) return if p.host then p.host.id else current_gid end
	local shown, group_hosts, order = {}, {}, {}
	for _, p in data.projects do
		local gid = group_of(p)
		if show_all_hosts or not data.host or gid == current_gid then
			table.insert(shown, p)
			order[p] = #shown
			if p.host then group_hosts[gid] = p.host end
		end
	end
	-- Stable by host: the current one first, the rest by name; order inside a host is kept.
	table.sort(shown, function(a, b)
		local ga, gb = group_of(a), group_of(b)
		if ga ~= gb then
			if ga == current_gid then return true end
			if gb == current_gid then return false end
			local na, nb = tostring(group_hosts[ga] and group_hosts[ga].name), tostring(group_hosts[gb] and group_hosts[gb].name)
			if na ~= nb then return na < nb end
			return tostring(ga) < tostring(gb)
		end
		return order[a] < order[b]
	end)
	local multi_host, first_gid = false, nil
	for i, p in shown do
		if i == 1 then first_gid = group_of(p) elseif group_of(p) ~= first_gid then multi_host = true end
	end
	local last_gid = nil
	local function host_divider(gid)
		local host = group_hosts[gid] or data.host
		local reach = host_info.reach(host)
		local note = if reach ~= "ok" then host_info.reason(host) elseif host and host.kind == "local" then "this computer" else (host_info.rtt(host) or "")
		local divider = el("div", "cp-host-divider cp-host-reach-" .. reach, {
			text("cp-host-dot" .. (if reach == "ok" then " cp-host-connected" elseif reach == "wait" then " cp-host-wait" else " cp-host-down"), "●"),
			text("cp-host-divider-name", tostring(host and host.name or "Host")),
			text("cp-host-divider-note", note),
		})
		divider.p.key = "host-divider" .. tostring(gid)
		return divider
	end
	-- Other hosts' activity, so work on a VPS shows without switching to it.
	local others = host_info.others(data.hosts, data.agents, current_gid)
	local others_sig = {}
	for _, entry in others do
		table.insert(others_sig, join(entry.host.id, entry.host.name, entry.reach, entry.working, entry.waiting, entry.total))
	end
	for _, p in shown do
		local gid = group_of(p)
		if multi_host and gid ~= last_gid then
			last_gid = gid
			table.insert(projects, host_divider(gid))
		end

		local workspace_key = tostring(p.id)
		local expanded = #p.tabs > 0 and (if data.workspace_expanded and data.workspace_expanded[workspace_key] ~= nil
			then data.workspace_expanded[workspace_key] else p.current == true
		)
		local picked = tostring(p.id) == lift_id
		-- Keep the normal click action: the window treats a click while a workspace
		-- is picked up as the drop, so a stale block tree cannot swallow the move.
		local row_action = (if #p.tabs == 0 then "select-workspace:" else "fold-workspace:") .. workspace_key
		local color_class = project_colors.class((data.project_colors or {})[p.name or ""])
		local drop = if lift_id and not picked then " cp-drop-target" else ""
		local park = parked[p.id] or parked[tostring(p.id)] or {}
		local signature = join(
			"workspace", p.id, p.name, p.current, p.busy_tabs, #p.tabs, expanded, picked,
			lift_id, lift_name, color_class, row_action, drop, #park
		)
		local project_row = cached(cache, "ws:" .. workspace_key, signature, function()
			local project = el("button", "cp-project" .. (if (p.busy_tabs or 0)>0 then " cp-workspace-busy" else "") .. (if p.current then " cp-current" else "") .. (if expanded then " cp-open" else ""), {
				icon("folder", "cp-project-icon" .. (if color_class then " " .. color_class else "")),
				project_text(p.name, "cp-label cp-project-name"), text("cp-count", (if (p.busy_tabs or 0)>0 then tostring(p.busy_tabs) .. " active · " else "") .. tostring(#p.tabs) .. (if #p.tabs == 1 then " tab" else " tabs")),
				icon("chev-r","cp-workspace-chevron"),
			}, nil, row_action)
			project.p.attrs = {["aria-current"]=if p.current then "true" else "false",["aria-expanded"]=if expanded then "true" else "false"}
			project.p.title = if lift_id
				then (if picked then "Cancel moving " .. p.name else "Move " .. (lift_name or "workspace") .. " here")
				else (if #p.tabs == 0 then "Select project · ⌘T to open a tab" else (if expanded then "Collapse " else "Expand ") .. p.name)
			local grip = el("button", "cp-workspace-grip", nil, "⠿", "lift-workspace:" .. workspace_key)
			grip.p.title = if picked then "Cancel move" else "Pick up to move, then click where it goes"
			grip.p.aria = if picked then "Cancel moving " .. p.name else "Move " .. p.name
			local add_tab = ui.button("", {
				icon="plus", title="New tab in " .. (p.name or "project"), aria="New tab in " .. (p.name or "project"),
				role="switchboard.workspace-add-tab", variant="quiet", size="sm",
				actions={click="new-workspace-tab:" .. workspace_key},
			})
			-- Classes, not attrs: Tern's view drops arbitrary attributes, so CSS never saw them.
			local row_children = {project, grip, add_tab}
			if #park > 0 then
				-- Hover or click shows the workspace's parked panes; the card is outside the scroller.
				local badge = el("button", "cp-workspace-park cp-park-" .. workspace_key, {
					icon("box","cp-workspace-park-icon"), text("cp-park-count", tostring(#park)),
				}, nil, "park-open:" .. workspace_key)
				badge.p.title = tostring(#park) .. (if #park == 1 then " parked pane in " else " parked panes in ") .. p.name
				badge.p.aria = badge.p.title
				table.insert(row_children, badge)
			end
			if drop ~= "" then table.insert(row_children, text("cp-drop-hint", "Drop here")) end
			table.insert(row_children, ui.button("", {
				icon="x", title="Close workspace", aria="Close workspace " .. p.name,
				role="switchboard.workspace-close", variant="quiet", size="sm",
				actions={click="close-workspace:" .. workspace_key},
			}))
			return ui.el("div", {class="cp-project-row" .. (if #park > 0 then " cp-has-park" else "") .. (if picked then " cp-picked" else "") .. drop, key="project-row" .. workspace_key}, row_children)
		end)
		table.insert(projects, project_row)
		if #park > 0 then
			local card_rows = {el("div","cp-park-title",{text("cp-park-title-label","Parked panes"),text("cp-park-title-count",tostring(#park))})}
			for _, entry in park do
				-- Rich row like an agent card: kind icon, title, then the kind and folder Tern shows for the block.
				local folder = paths.basename(entry.cwd)
				local meta = PARK_KIND_LABELS[entry.kind] or (entry.kind or "Block")
				if folder then meta = meta .. " · " .. folder end
				local row = el("button", "cp-park-row", {
					icon(PARK_ICONS[entry.kind] or "box","cp-park-icon"),
					el("div","cp-park-copy",{
						text("cp-park-name", entry.title),
						text("cp-park-meta", meta),
					}),
				}, nil, "unpark:" .. string.format("%.0f",entry.pane) .. ":" .. workspace_key)
				row.p.title = entry.title .. " · " .. meta .. (if entry.cwd then "\n" .. entry.cwd else "")
				table.insert(card_rows, row)
			end
			table.insert(park_cards, ui.el("div", {class="cp-park-card cp-park-card-" .. workspace_key .. (if data.park_open == workspace_key then " cp-park-open" else ""), key="park-card-" .. workspace_key}, card_rows))
			-- The trigger sits inside the scroller; the card is its sibling. `:has` on the section keeps them in step.
			table.insert(park_sheets, string.format(
				".cp-projects-section:has(.cp-park-%s:hover) .cp-park-card-%s, .cp-projects-section:has(.cp-park-%s:focus) .cp-park-card-%s, .cp-projects-section:has(.cp-park-card-%s:hover) .cp-park-card-%s { display:flex; }",
				workspace_key, workspace_key, workspace_key, workspace_key, workspace_key, workspace_key))
		end
		if expanded then
			-- One empty tab is enough: the focused one if it is empty, else the first.
			local keep_empty
			for _, t in p.tabs do
				if t.empty and (keep_empty == nil or t.pane == focused) then keep_empty = t.id end
			end
			for _, t in p.tabs do
				if t.empty and t.id ~= keep_empty then continue end
				local tab_key = string.format("%.0f",t.id)
				local signature = join(
					"tab", t.id, t.name, t.secondary, t.pane, t.pane_count, t.empty,
					t.floats, layout_key(t.layout), t.pane == focused, show_tab_meta
				)
				local tab_row = cached(cache, "tab:" .. tab_key, signature, function()
					local copy = if t.empty then
						el("div","cp-tab-empty-state",{el("span","cp-tab-empty-mark"),text("cp-tab-empty-title","Empty")})
					else
						el("div","cp-tab-copy",(function()
							local copy = {text("cp-tab-title",t.name)}
							if t.secondary and show_tab_meta then table.insert(copy,text("cp-tab-secondary",t.secondary)) end
							return copy
						end)())
					local children = {copy}
					-- A lone pane says nothing the title doesn't, so only splits and floating panes get a miniature.
					local floats = t.floats or 0
					if t.layout and not t.empty and (not t.layout.pane or floats > 0) then
						local shapes = {miniature(t.layout,1)}
						if floats > 0 then table.insert(shapes, el("div","cp-mini-float",if floats > 1 then {text("cp-mini-float-n",tostring(floats))} else nil)) end
						table.insert(children,ui.el("div",{class="cp-mini",attrs={["aria-hidden"]="true"}},shapes))
					end

					local button = el("button", "cp-tab" .. (if t.empty then " cp-tab-empty" else "") .. (if t.pane == focused then " cp-selected" else ""),children,nil,"pane:" .. string.format("%.0f",t.pane))
					button.p.key="tab" .. tab_key
					button.p.title = (if t.empty then "Empty" else t.name) .. " · " .. tostring(t.pane_count or 1) .. " panes"
					button.p.aria = button.p.title
					button.p.attrs = {["aria-pressed"]=if t.pane == focused then "true" else "false"}
					local close = ui.button("", {
						icon="x", title="Close tab", aria="Close " .. t.name,
						role="switchboard.tab-close", variant="quiet", size="sm",
						actions={click="close-tab:" .. tab_key},
					})
					close.p.key="close-tab" .. tab_key
					return ui.el("div", {class="cp-tab-row",key="tab-row" .. tab_key}, {button,close})
				end)
				table.insert(projects, tab_row)
			end
		end
	end
	if #projects == 0 then table.insert(projects, el("p", "cp-empty", nil, "No workspaces open")) end
	local agents = {}
	local function render_agent(a)
		local p = a.progress
		local subagents = a.subagents or {}
		local todo=progress.visible_todo(p,a.state,a.progress_completed_at,data.now)
		-- A parent with subagents keeps its last todo bar as history; the time hide
		-- would remove the very row the disclosure sits beside.
		if not todo and #subagents > 0 and p and p.todo then todo = p.todo end
		local color_class = a.project and project_colors.class((data.project_colors or {})[a.project]) or "-"
		local sub_open = data.subagents_expanded and data.subagents_expanded[string.format("%.0f", a.pane)] == true
		local signature = join(
			"agent", a.pane, a.name, a.project, a.model, a.state, a.finished, a.finished_at, a.progress_completed_at,
			a.host and join(a.host.id, a.host.kind, a.host.state, a.host.name) or "-",
			a.isolation and join(a.isolation.kind, a.isolation.dirty, a.isolation.name, a.isolation.detail) or "-",
			a.activity_status, a.unavailable, a.harness, a.cwd,
			show_hosts, show_steps, show_status, show_state_text, show_project, show_model, show_isolation, show_todo, show_subagents,
			a.pane == focused, a.pinned,
			todo and todo.done or "-", todo and todo.total or "-",
			color_class, sub_open, progress_key(p), subagents_key(subagents)
		)
		return cached(cache, "agent:" .. tostring(a.pane), signature, function()
		local unreachable = a.host ~= nil and not host_info.reachable(a.host)
		local state_label = if unreachable then "Unreachable" elseif a.state == "idle" and (a.finished or (a.finished_at or 0) > 0) then "Finished" else (LABELS[a.state] or a.state)
		local metadata = {}
		if a.host and show_hosts then
			local badge=el("span","cp-agent-host cp-agent-host-" .. a.host.kind .. (if a.host.state~="connected" then " cp-agent-host-offline" else ""))
			badge.p.attrs={["aria-label"]=(if a.host.kind=="local" then "Local" else "Remote") .. " host · " .. a.host.name}
			table.insert(metadata,badge)
		end
		if show_project then table.insert(metadata,project_text(a.project,"cp-agent-project")) end
		if a.isolation and show_isolation then
			local iso=a.isolation
			local badge=text("cp-agent-isolation cp-agent-isolation-" .. iso.kind .. (if iso.dirty then " cp-agent-isolation-dirty" else ""), iso.kind)
			badge.p.title=(if iso.kind == "co" then "Checkout" else "Worktree") .. ": " .. iso.name .. " · " .. iso.detail
			badge.p.attrs={["aria-label"]=badge.p.title}
			table.insert(metadata,badge)
		end
		if a.model and show_model then table.insert(metadata,text("cp-agent-model",a.model)) end
		local top = {}
		if a.harness then table.insert(top, harness_mark(a.harness)) end
		table.insert(top, text("cp-label", a.name))
		if show_status then
			local badge = { if a.state == "working" and not unreachable then keyed(el("span","cp-working-orbit",{el("span","cp-orbit-core")}),"orbit") else icon(state_icon(if unreachable then "unreachable" else a.state, a.finished or (a.finished_at or 0) > 0),"cp-state-icon") }
			if show_state_text then table.insert(badge, text("cp-state", state_label)) end
			table.insert(top, el("div", "cp-agent-status", badge))
		end
		local children = {el("div", "cp-agent-top", top)}
		if #metadata > 0 then table.insert(children, el("div", "cp-agent-bottom",metadata)) end
		local step_node
		-- A worker's own step explains a vibe_wait parent better than the wait tool itself.
		local worker
		for _, child in subagents do
			if child.step and child.state == "working" then worker = child break end
		end
		if not worker then
			for _, child in subagents do if child.step then worker = child end end
		end
		if show_steps and worker then
			local title = worker.title or worker.name or worker.id
			step_node = el("div","cp-step cp-step-working cp-step-worker",{el("span","cp-subagent-bot"),text("cp-step-label",title .. " · " .. worker.step)})
		elseif show_steps and p and #p.steps > 0 then
			local step = p.steps[#p.steps]
			local mark = TOOL_ICONS[step.tool or ""] or (if step.status == "failed" then "error" elseif step.status == "running" then "timer" elseif step.status == "done" then "check" else "minus")
			step_node = el("div","cp-step cp-step-" .. step.status,{icon(mark,"cp-step-icon"),text("cp-step-label",step.label)})
		elseif show_steps and (a.activity_status or a.unavailable) then
			local label = ACTIVITY_LABELS[a.activity_status] or "Activity unavailable"
			step_node = text("cp-activity-label" .. (if a.activity_status=="working" then " cp-activity-working" else ""),label)
		end
		-- Cards on a host that cannot be reached keep their last state; say so instead of showing it.
		if unreachable then step_node = text("cp-activity-label cp-activity-unreachable", host_info.reason(a.host)) end
		if step_node then table.insert(children, step_node) end
		if show_todo and todo and not unreachable then
			local count = tostring(todo.done) .. " / " .. tostring(todo.total)
			local count_node = text("cp-progress-count", count)
			count_node.p.title = tostring(todo.done) .. " of " .. tostring(todo.total) .. " tasks done"
			local meter = ui.node("meter", {
				value=todo.done/todo.total, size="sm", role="switchboard.progress", tone="accent",
				aria=count .. " tasks completed",
			})
			table.insert(children, el("div", "cp-agent-progress", {meter, count_node}))
		end
		local pane_key=string.format("%.0f",a.pane)
		local agent = el("button", "cp-card-agent" .. pane_key .. " cp-agent cp-" .. (if unreachable then "unreachable" else a.state) .. (if a.pane == focused then " cp-agent-selected" else ""), children, nil, "pane:" .. pane_key)
		local hint={a.name}
		if a.host then table.insert(hint,(if a.host.kind=="local" then "Local · " else "Remote · ") .. a.host.name .. (if unreachable then " · " .. host_info.reason(a.host) else "")) end
		if a.cwd and a.cwd~="" then table.insert(hint,a.cwd) end
		if p and #p.steps>0 then
			for i=math.max(1,#p.steps-2),#p.steps do
				local step=p.steps[i]
				table.insert(hint,(if step.status=="running" then "◌ " elseif step.status=="failed" then "× " else "✓ ") .. step.label)
			end
		end
		agent.p.title=table.concat(hint,"\n")
		agent.p.key="agent" .. pane_key
		agent.p.aria = a.name .. " · " .. state_label .. (if a.host then " · " .. a.host.kind .. " · " .. a.host.name else "")
		agent.p.attrs = {["aria-pressed"]=if a.pane == focused then "true" else "false"}
		-- Same pattern as a workspace tab row: sibling controls (never nested in the card button) that
		-- pin the agent and close its tab.
		local function with_controls(card)
			local pin_title = (if a.pinned then "Unpin " else "Pin ") .. a.name
			local pin = ui.button("", {
				icon="pin", title=pin_title, aria=pin_title,
				role="switchboard.agent-pin", variant="quiet", size="sm", on=a.pinned == true,
				actions={click="pin-agent:" .. pane_key},
			})
			pin.p.key = "pin-agent" .. pane_key
			local close = ui.button("", {
				icon="x", title="Close tab", aria="Close " .. a.name,
				role="switchboard.agent-close", variant="quiet", size="sm",
				actions={click="close-agent:" .. pane_key},
			})
			close.p.key = "close-agent" .. pane_key
			return ui.el("div", {class="cp-agent-row"}, {card, pin, close})
		end
		if not show_subagents or #subagents == 0 then return with_controls(agent) end

		local parent_pane = pane_key
		local expanded = data.subagents_expanded and data.subagents_expanded[parent_pane] == true
		local running = 0
		for _, child in subagents do
			if child.state == "working" or child.state == "waiting_input" then running += 1 end
		end
		local summary = tostring(#subagents) .. (if running > 0 then " · " .. tostring(running) .. " running" else "")
		local hub = el("button", "cp-subagent-hub", {el("span", "cp-subagent-bot")}, nil, "hub:" .. parent_pane)
		hub.p.key = "subagent-hub" .. parent_pane
		hub.p.title = "Open agents hub for " .. a.name
		hub.p.aria = "Open agents hub for " .. a.name
		local toggle = el("button", "cp-subagent-toggle" .. (if expanded then " cp-subagent-open" else ""), {
			text("cp-subagent-label", summary),
			icon("chev-r", "cp-subagent-chevron"),
		}, nil, "subagents:" .. parent_pane)
		toggle.p.key = "subagents-toggle" .. parent_pane
		toggle.p.title = (if expanded then "Hide " else "Show ") .. tostring(#subagents) .. " subagents"
		toggle.p.aria = (if expanded then "Hide " else "Show ") .. tostring(#subagents) .. " subagents for " .. a.name
		toggle.p.attrs = {["aria-expanded"]=if expanded then "true" else "false"}
		local branch_children = {el("div","cp-subagent-bar",{hub,toggle})}
		-- Children always render; CSS shows them while the toggle is open, so the sidebar block can
		-- flip the disclosure locally without waiting for the window to rebuild the tree.
		do
			local child_cards = {}
			for _, child in subagents do
				local child_title = child.title or child.name or (if child.id ~= nil then "Subagent " .. tostring(child.id) else "Subagent")
				local child_state = child.state or "Unknown"
				-- OMP writes its task spawn result once with pending rows and never
				-- updates it. Show those rows as closed history, not live queued workers.
				local display_state = if child_state == "queued" then "closed" else child_state
				local child_state_label = if display_state == "closed" then "Closed" else LABELS[child_state] or child_state
				local state_class = if SUBAGENT_STATES[display_state] then display_state else "other"
				local state_badge = {icon(state_icon(display_state, child.finished or (child.finished_at or 0) > 0),"cp-subagent-state-icon")}
				if show_state_text then table.insert(state_badge, text("cp-subagent-state-text", child_state_label)) end
				local latest = child.error or child.latest_step or child.step or child.summary or child.result
				if type(latest) == "table" then latest = latest.label or latest.text or latest.summary end
				local detail = {}
				if child.model and child.model ~= "" then table.insert(detail, child.model) end
				if latest and latest ~= "" then table.insert(detail, tostring(latest)) end
				local child_content = {
					el("div", "cp-subagent-top", {
						text("cp-subagent-name", child_title), el("span","cp-subagent-state cp-subagent-state-" .. state_class, state_badge),
					}),
				}
				if #detail > 0 then table.insert(child_content, text("cp-subagent-detail", table.concat(detail," · "))) end
				local action = if display_state == "closed" then nil
					elseif child.pane ~= nil then "pane:" .. string.format("%.0f",child.pane)
					elseif child.id ~= nil then "subagent:" .. parent_pane .. ":" .. percent_encode(child.id)
					else nil
				local child_class="cp-subagent-card" .. (if display_state=="idle" or display_state=="failed" or display_state=="closed" then " cp-subagent-muted" else "")
				local child_card = if action then el("button", child_class, child_content, nil, action)
					else el("div", child_class, child_content)
				child_card.p.key = "subagent" .. parent_pane .. (if child.id ~= nil then percent_encode(child.id) else child_title)
				child_card.p.title = child_title .. " · " .. child_state_label
				if action then child_card.p.aria = child_title .. " · " .. child_state_label .. (if #detail > 0 then " · " .. table.concat(detail," · ") else "") end
				table.insert(child_cards, child_card)
			end
			table.insert(branch_children, ui.el("div", {class="cp-subagents", key="subagents" .. parent_pane}, child_cards))
		end
		return with_controls(ui.el("div", {class="cp-agent-parent-row", key="agent-row" .. parent_pane}, {agent, ui.el("div", {class="cp-subagent-branch", key="subagent-branch" .. parent_pane}, branch_children)}))
		end)
	end
	for _, a in data.agents do table.insert(agents,render_agent(a)) end
	-- Agents that were seen and have since closed stay in the list, dimmed, until the broom clears them.
	local closed = if show_closed then data.closed or {} else {}
	local seen_closed = {}
	for i, entry in closed do
	-- One session can sit in history twice (resumed under a new pane); Tern rejects duplicate child keys.
	local dup_key = tostring(entry.session or entry.pane or i)
	if seen_closed[dup_key] then continue end
	seen_closed[dup_key] = true
		local color_class = entry.project and project_colors.class((data.project_colors or {})[entry.project]) or "-"
		-- `at` is part of the pin ref for sessionless history, so a changed ref rebuilds the row.
		local signature = join("closed", entry.session, entry.name, entry.project, entry.model, entry.pane, entry.cwd, entry.at, color_class, show_project, show_model, show_status, show_state_text)
		-- Identity, not list position: a closed card keeps its slot when others open or close, so
		-- the sidebar shell does not change and only the touched card is patched.
		local closed_key = tostring(entry.session or entry.pane or i)
		local card = cached(cache, "closed:" .. closed_key, signature, function()
			local detail = {}
			if show_project then table.insert(detail, project_text(entry.project, "cp-agent-project")) end
			if entry.model and show_model then table.insert(detail, text("cp-agent-model", entry.model)) end
			-- A closed chat with a known session can be reopened; old history stays inert.
			local resumable = type(entry.session) == "string" and entry.session ~= ""
			local top = {text("cp-label", entry.name)}
			if show_status then
				local badge = {icon(state_icon("closed", false),"cp-state-icon")}
				if show_state_text then table.insert(badge, text("cp-state", "Closed")) end
				table.insert(top, el("div", "cp-agent-status", badge))
			end
			local card_children = {el("div", "cp-agent-top", top)}
			if #detail > 0 then table.insert(card_children, el("div", "cp-agent-bottom", detail)) end
			local node = el(if resumable then "button" else "div", "cp-agent cp-closed" .. (if resumable then " cp-resumable" else ""), card_children, nil, if resumable then "resume-session:" .. entry.session else nil)
			node.p.title = entry.name .. (if entry.cwd and entry.cwd ~= "" then "\n" .. entry.cwd else "") .. (if resumable then "\n· Click to reopen session" else "")
			if resumable then node.p.aria = entry.name .. " · Click to reopen session" end
			return node
		end)
		-- The closed card has no close x, so its pin sits alone on the right. The row is its
		-- own slot, so a repaint with nothing changed builds no nodes.
		local ref = pin_ref(entry, i)
		local row_sig = join(signature, ref, entry.name)
		local row = cached(cache, "closed-row:" .. closed_key, row_sig, function()
			local pin = ui.button("", {
				icon="pin", title="Pin " .. (entry.name or "agent"), aria="Pin " .. (entry.name or "agent"),
				role="switchboard.closed-pin", variant="quiet", size="sm",
				actions={click="pin-closed:" .. ref},
			})
			pin.p.key = "pin-closed:" .. closed_key
			return ui.el("div", {class="cp-agent-row cp-closed-row", key="closed-row:" .. closed_key}, {card, pin})
		end)
		table.insert(agents, row)
	end
	if #agents == 0 then table.insert(agents, el("p", "cp-empty", nil, "No agents detected\nAgents appear here when opened in Tern.")) end
	-- Pins live on their own board under the Agents heading. It is always in the DOM (hover
	-- reveals it) and only its open class changes with a click.
	local pins = data.pinned or {}
	local pin_cards, pin_sig = {}, {}
	do
		local live_by_pane = {}
		for _, a in data.agents do live_by_pane[string.format("%.0f", a.pane)] = a end
		for index, pin in pins do
			local pane_key = if pin.pane ~= nil then string.format("%.0f", pin.pane) else nil
			local live = if pin.live == true and pane_key then live_by_pane[pane_key] else nil
			local state = if live then tostring(live.state or "idle") else "closed"
			local state_label = if live then (LABELS[state] or state) else "Closed"
			local resumable = not live and type(pin.session) == "string" and pin.session ~= ""
			local hot = live ~= nil and live.pane == focused
			local color_class = project_colors.class(pin.project and (data.project_colors or {})[pin.project])
			local ref = pin_ref(pin, index)
			-- `at` can repeat (several agents first seen in one update); session or cwd+pane keeps slot keys unique.
			local pin_id = pin.session or table.concat({string.format("%.0f", pin.at or index), pane_key or "-", pin.cwd or ""}, ":")
			local p = live and live.progress
			local todo = if live then progress.visible_todo(p, live.state, live.progress_completed_at, data.now) else nil
			local hint = {pin.name or "Agent", state_label}
			if pin.project and pin.project ~= "" then table.insert(hint, pin.project) end
			if pin.model then table.insert(hint, pin.model) end
			if pin.cwd and pin.cwd ~= "" then table.insert(hint, pin.cwd) end
			table.insert(hint, if live then "Click to focus" elseif resumable then "Click to reopen" else "No session to reopen")
			local signature = join(
				pin.name, pin.project, pin.model, pin.cwd, pin.session, pin.live, state, state_label, ref,
				color_class or "-", hot, resumable, live and live.activity_status or "-", live and live.unavailable or "-",
				todo and todo.done or "-", todo and todo.total or "-", progress_key(p),
				show_project, show_status, show_state_text, show_todo
			)
			pin_sig[#pin_sig + 1] = signature
			local card = cached(cache, "pin:" .. pin_id, signature, function()
				-- Project and state stay; model and folder are in the hover tooltip.
				local meta = {}
				if show_project then table.insert(meta, project_text(pin.project, "cp-pin-card-project")) end
				if show_status then
					local badge = {icon(state_icon(state, live and (live.finished or (live.finished_at or 0) > 0)),"cp-pin-state-icon")}
					if show_state_text then table.insert(badge, text("cp-pin-card-state-text", state_label)) end
					table.insert(meta, el("span","cp-pin-card-state cp-pin-card-state-" .. state, badge))
				end
				local content = {
					-- State stays on the metadata line so the agent name owns the full head width.
					el("div", "cp-pin-card-head", {
						text("cp-pin-dot", "●"),
						text("cp-pin-card-name", pin.name or "Agent"),
					}),
				}
				if #meta > 0 then table.insert(content, el("div", "cp-pin-card-meta", meta)) end
				if live and p and #p.steps > 0 then
					local step = p.steps[#p.steps]
					local mark = TOOL_ICONS[step.tool or ""] or (if step.status == "failed" then "error" elseif step.status == "running" then "timer" elseif step.status == "done" then "check" else "minus")
					table.insert(content, el("div", "cp-step cp-step-" .. step.status, {icon(mark, "cp-step-icon"), text("cp-step-label", step.label)}))
				elseif live and (live.activity_status or live.unavailable) then
					table.insert(content, text("cp-activity-label" .. (if live.activity_status=="working" then " cp-activity-working" else ""), ACTIVITY_LABELS[live.activity_status] or "Activity unavailable"))
				end
				if show_todo and todo then
					local count = tostring(todo.done) .. " / " .. tostring(todo.total)
					local count_node = text("cp-progress-count", count)
					count_node.p.title = tostring(todo.done) .. " of " .. tostring(todo.total) .. " tasks done"
					local meter = ui.node("meter", {value=todo.done/todo.total, size="sm", role="switchboard.progress", tone="accent", aria=count .. " tasks completed"})
					table.insert(content, el("div", "cp-agent-progress", {meter, count_node}))
				end
				local action = if live then "pane:" .. pane_key elseif resumable then "resume-session:" .. pin.session else nil
				local node = el(if action then "button" else "div",
					"cp-pin-card cp-pin-" .. state .. (if live then "" else " cp-pin-card-closed") .. (if hot then " cp-pin-card-focused" else ""),
					content, nil, action)
				node.p.key = "pin-card:" .. pin_id
				node.p.title = table.concat(hint, " · ")
				node.p.aria = node.p.title
				local unpin = ui.button("", {
					icon="pin", title="Unpin " .. (pin.name or "agent"), aria="Unpin " .. (pin.name or "agent"),
					role="switchboard.agent-unpin", variant="quiet", size="sm", on=true,
					actions={click="unpin-pin:" .. ref},
				})
				unpin.p.key = "unpin:" .. pin_id
				return ui.el("div", {class="cp-pin-card-item", key="pin:" .. pin_id}, {node, unpin})
			end)
			table.insert(pin_cards, card)
		end
	end
	local pin_root_sig = if #pins > 0 then table.concat(pin_sig, SEP) else "-"
	local pin_board = cached(cache, "pin-board", join(data.pins_open == true, #pins, pin_root_sig), function()
		local body = if #pins > 0
			then ui.el("div", {class="cp-pin-board-grid", key="pin-board-grid"}, pin_cards)
			else el("p", "cp-pin-board-empty", nil, "No pinned agents\nPin an agent from its card.")
		local head = el("div", "cp-pin-board-head", {text("cp-pin-board-title", "Pinned agents"), text("cp-pin-board-count", tostring(#pins))})
		head.p.key = "pin-board-head"
		return ui.el("div", {class="cp-pin-board" .. (if data.pins_open then " cp-pin-board-open" else ""), key="pin-board"}, {head, body})
	end)
	-- The counts change with almost every agent transition; memoizing them keeps the shell
	-- fingerprint stable so those transitions travel as a small card patch instead of a full tree.
	local live = cached(cache, "live:", tostring(data.running) .. "/" .. tostring(#data.agents), function()
		if data.running > 0 then
			return el("span", "cp-agent-live", {el("span","cp-live-dot"),
				text("cp-agent-live-n", tostring(data.running)), text("cp-count", "· " .. tostring(#data.agents))})
		end
		return text("cp-count", tostring(#data.agents))
	end)
	local providers, provider_order = {}, {}
	for _, q in (if show_quotas then data.quotas or {} else {}) do
		if not providers[q.provider] then providers[q.provider]={}; table.insert(provider_order,q.provider) end
		table.insert(providers[q.provider],q)
	end
	table.sort(provider_order)
	local quota_nodes, quota_sheets, quota_popovers = {}, {}, {}
	for provider_index, provider in provider_order do
		local limits = providers[provider]
		-- Stable window order: short window, long window, then additional quota.
		table.sort(limits,function(a,b) return a.label < b.label end)
		local low = false
		for _, q in limits do if not q.stale and q.remaining < 0.1 then low=true; break end end
		-- The reset text is a minute countdown; only its change should rebuild the popover.
		local reset_text = {}
		local parts = {"quota", tostring(provider_index), provider, tostring(low), tostring(high_contrast)}
		for i, q in limits do
			reset_text[i] = if q.stale then "Updating…" else (usage.reset_countdown(q.reset_at,data.quota_now) or "Reset time not reported")
			parts[#parts + 1] = join(q.label, q.remaining, q.stale, q.reset_at, reset_text[i])
		end
		local cluster = cached(cache, "quota:" .. tostring(provider_index), table.concat(parts, SEP), function()
			local segments = {}
			-- Sunlight palette for the ring: the default fills and track are dim and vanish in glare.
			local svg = arc.svg(limits, if high_contrast then {accent="#e8eef7",warn="#ffc23d",bad="#ff6b78",track="#c3ccd8"} else nil)
			local uri = percent_encode(svg)
			local style = '.switchboard .cp-quota-' .. provider_index .. ' .cp-ring { background-image:url("data:image/svg+xml,' .. uri .. '"); }'
			local logo = PROVIDER_LOGOS[provider]
			if logo then table.insert(segments,icon(logo,"cp-ring-monogram"))
			else table.insert(segments,text("cp-ring-monogram",string.upper(string.sub(PROVIDER_NAMES[provider] or provider,1,1)))) end
			if low then table.insert(segments,ui.el("span",{class="cp-limit-alert",text="!",attrs={["aria-label"]="Low quota"}})) end
			local details = {}
			for i, q in limits do
				local percent = math.floor(q.remaining*100+0.5)
				local reading=if q.stale then "Updating…" else tostring(percent) .. "% left"
				table.insert(details,el("div","cp-quota-detail" .. (if not q.stale and q.remaining < 0.1 then " cp-quota-detail-low" else ""),{
					el("div","cp-quota-detail-head",{text("cp-label",q.label),text("cp-quota-percent",reading)}),
					ui.node("meter",{value=q.remaining,size="sm",role="switchboard.quota-meter",tone=if not q.stale and q.remaining < 0.1 then "bad" elseif q.remaining < 0.25 then "warn" else "accent",aria=q.label .. " " .. percent .. "% remaining"}),
					text("cp-quota-reset",reset_text[i]),
				}))
			end
			local heading = {text("cp-label",PROVIDER_NAMES[provider] or provider),text("cp-quota-source","OMP · LOCAL")}
			if logo then table.insert(heading,1,icon(logo,"cp-quota-logo")) end
			local popup = el("div","cp-quota-popover cp-quota-popover-" .. provider_index .. (if low then " cp-popup-low" else ""),{
				el("div","cp-quota-popover-head",heading),
				text("cp-quota-note",if low then "Low quota · less than 10% remains" else "Available quota"),
				el("div","cp-quota-details",details),
				text("cp-quota-footnote","Click to refresh provider limits"),
			})
			local ring = ui.el("button",{class="cp-quota cp-quota-" .. provider_index .. (if low then " cp-quota-low" else ""),attrs={["aria-label"]=(PROVIDER_NAMES[provider] or provider) .. " quota windows" .. (if low then ": low quota" else "")},actions={click="usage"}}, {
				el("div","cp-ring",segments),
			})
			return {
				ring=ring,
				popup=popup,
				style=style,
				hover=".switchboard:has(.cp-quota-" .. provider_index .. ":hover) .cp-quota-popover-" .. provider_index .. ", .switchboard:has(.cp-quota-" .. provider_index .. ":focus-visible) .cp-quota-popover-" .. provider_index .. " { display:flex; flex-direction:column; gap:10px; }",
			}
		end)
		table.insert(quota_nodes,cluster.ring)
		table.insert(quota_popovers,cluster.popup)
		table.insert(quota_sheets,cluster.style)
		table.insert(quota_sheets,cluster.hover)
	end

	-- Every tern.ui call costs milliseconds in Tern, and the shell is ~40 of them: when no card rebuilt and
	-- no shell input moved, the last tree is still exact, so the 2 s heartbeat repaint builds nothing.
	local shortcut_sig = {}
	for _, shortcut in data.shortcuts or {} do shortcut_sig[#shortcut_sig + 1] = join(shortcut.icon, shortcut.label, shortcut.action, shortcut.block) end
	local park_sig = {}
	for id, list in data.parked or {} do
		park_sig[#park_sig + 1] = tostring(id)
		for _, entry in list do park_sig[#park_sig + 1] = join(entry.pane, entry.title, entry.kind) end
	end
	local h, sizes = data.host, section_sizes.read(data.section_sizes)
	local root_sig = join(
		data.sidebar_pane, data.sidebar_host, data.workspace_lift, data.quota_state,
		data.inbox_count, data.update_ready, data.park_open, data.restore_tree, data.restore_tabs, data.restore_sig,
		show_closed, show_steps, show_hosts, show_quotas, show_status, show_project, show_model,
		show_isolation, show_todo, show_tab_meta, show_subagents, show_launchers, padding, spacing, top_pad, show_state_text, brand_left, show_brand,
		#shown, #data.agents, #closed,
		data.pins_open, #pins, pin_root_sig,
		h and join(h.id, h.kind, h.state, h.name) or "-", show_all_hosts, table.concat(others_sig, SEP), sizes[1], sizes[2],
		table.concat(shortcut_sig, SEP), table.concat(park_sig, SEP), table.concat(slot_order, SEP)
	)
	local memo = cache and root_memos[cache]
	if memo and memo.sig == root_sig and #cache.changed() == 0 then return memo.tree, memo.sheet end

	local host_nodes = {}
	if data.host then
		local h = data.host
		local reach = host_info.reach(h)
		local rtt = host_info.rtt(h)
		local tip = "Switch Tern host · " .. h.name .. (if rtt then " · " .. rtt else "") .. (if reach ~= "ok" then "\n" .. host_info.reason(h) else "") .. "\nRunning tasks stay on their original host."
		local host = ui.el("button",{class="cp-host cp-host-reach-" .. reach,title=tip,
			attrs={["aria-label"]="Switch host: " .. h.name},actions={click="switch-host"}}, {
			text("cp-host-dot" .. (if reach == "ok" then " cp-host-connected" elseif reach == "wait" then " cp-host-wait" else " cp-host-down"),"●"),
			text("cp-host-kind",if h.kind == "local" then "LOCAL" else tostring(h.name or "VPS")),icon("chev-r","cp-host-chevron"),
		})
		table.insert(host_nodes,host)
	end
	local other_nodes = {}
	for _, entry in others do
		local dot = if entry.reach == "ok" then " cp-host-connected" elseif entry.reach == "wait" then " cp-host-wait" else " cp-host-down"
		local busy = if entry.waiting > 0 then " cp-host-needs" elseif entry.working > 0 then " cp-host-busy" else ""
		local row = ui.el("button",{class="cp-host-other cp-host-reach-" .. entry.reach .. busy,
			title=tostring(entry.host.name) .. " · " .. host_info.summary(entry) .. "\nClick to switch to this host.",
			attrs={["aria-label"]="Switch to " .. tostring(entry.host.name) .. ": " .. host_info.summary(entry)},
			actions={click="host-pick:" .. tostring(entry.host.id)}}, {
			text("cp-host-dot" .. dot,"●"),
			text("cp-host-other-name", tostring(entry.host.name)),
			text("cp-host-other-note", host_info.summary(entry)),
		})
		row.p.key = "host-other" .. tostring(entry.host.id)
		table.insert(other_nodes,row)
	end
	local function search_button(act, label)
		local button = el("button", "cp-search", {icon("search","cp-search-icon")}, nil, act)
		button.p.key = act
		button.p.title = label
		button.p.attrs = {["aria-label"]=label}
		return button
	end
	local workspaces_tools = el("div","cp-heading-tools",{
		text("cp-count", tostring(#shown)),
		search_button("search-workspaces", "Search workspaces"),
		el("button", "cp-workspace-add", {icon("plus","cp-workspace-add-icon")}, nil, "new-workspace"),
	})
	local workspaces_end_children = {}
	if #host_nodes > 0 then table.insert(workspaces_end_children, el("div","cp-hosts",host_nodes)) end
	local workspaces_end = el("div","cp-heading-end",workspaces_end_children)
	local projects_heading = el("div", "cp-heading", {
		el("div","cp-heading-main",{text("cp-workspaces-title", "Workspaces"), workspaces_tools}),
		workspaces_end,
	})
	local projects_section = {
		projects_heading,
	}
	if #other_nodes > 0 then table.insert(projects_section, el("div","cp-hosts-others",other_nodes)) end
	table.insert(projects_section, ui.el("div", {class="cp-projects" .. (if data.workspace_lift then " cp-lift" else "")}, projects))
	if (data.restore_tree or 0) > 0 then
		-- A daemon reset left saved projects out of the live tree: rebuild them without spawning agents.
		local restore = el("button", "cp-restore-tree", {
			icon("undo","cp-restore-icon"),
			el("div","cp-restore-copy",{
				text("cp-restore-label","Restore saved tree"),
				text("cp-restore-sub", tostring(data.restore_tree) .. (if data.restore_tree == 1 then " project" else " projects") .. (if (data.restore_tabs or 0) > 0 then " · " .. tostring(data.restore_tabs) .. (if data.restore_tabs == 1 then " agent tab kept" else " agent tabs kept") else "")),
			}),
		}, nil, "restore-tree")
		restore.p.title = "Recreate the saved projects; their agent tabs stay resumable in Closed"
		local discard = ui.button("", {
			icon="trash", title="Discard saved tree", aria="Discard saved tree",
			role="switchboard.restore-discard", variant="quiet", size="sm",
			actions={click="discard-restore"},
		})
		discard.p.key = "restore-discard"
		-- Hover preview: exactly what the plan would rebuild, so restoring is an informed choice.
		local preview_rows = {el("div","cp-restore-preview-head",{
			text("cp-restore-preview-title","Will restore"),
			text("cp-restore-preview-count", tostring(data.restore_tree) .. (if data.restore_tree == 1 then " project" else " projects") .. " · " .. tostring(data.restore_tabs or 0) .. (if data.restore_tabs == 1 then " agent tab" else " agent tabs")),
		})}
		for _, saved in data.restore_projects or {} do
			if type(saved) ~= "table" then continue end
			local tabs = saved.tabs or {}
			local project_row = el("div","cp-restore-project",{
				project_text(saved.name,"cp-restore-name"),
				text("cp-restore-meta", tostring(#tabs) .. (if #tabs == 1 then " agent tab" else " agent tabs")),
			})
			project_row.p.title = saved.path or saved.name or ""
			table.insert(preview_rows, project_row)
			if #tabs == 0 then
				table.insert(preview_rows, text("cp-restore-tab cp-restore-empty","No agent tabs"))
			else
				for _, tab in tabs do
					local row = el("div","cp-restore-tab",{
						text("cp-restore-tab-title", tab.title or "Agent tab"),
						text("cp-restore-tab-meta", "agent tab"),
					})
					row.p.title = (tab.title or "Agent tab") .. (if tab.cwd then "\n" .. tab.cwd else "")
					table.insert(preview_rows, row)
				end
			end
		end
		local preview = el("div","cp-restore-preview",preview_rows)
		preview.p.key = "restore-preview"
		local restore_row = el("div","cp-restore-row",{restore, discard, preview})
		restore_row.p.key = "restore-row"
		table.insert(projects_section,1,restore_row)
	end
	for _, card in park_cards do table.insert(projects_section, card) end
	local tools = {}
	local pin_title = "Pinned agents · " .. (if #pins > 0 then tostring(#pins) else "none yet")
	table.insert(tools, search_button("search-agents", "Search agent tabs and sessions"))
	local pin_children = {icon("pin", "cp-pins-icon")}
	if #pins > 0 then table.insert(pin_children, text("cp-pin-count", tostring(#pins))) end
	local pin_toggle = el("button", "cp-pins-toggle" .. (if data.pins_open then " cp-pins-open" else ""), pin_children, nil, "toggle-pins")
	pin_toggle.p.key = "pins-toggle"
	pin_toggle.p.title = pin_title
	pin_toggle.p.attrs = {["aria-label"]=pin_title}
	table.insert(tools, pin_toggle)
	if #closed > 0 then
		-- Tern ships no broom icon; cp-broom-icon draws one in CSS.
		local broom = el("button", "cp-broom", {el("span", "cp-broom-icon")}, nil, "clear-history")
		broom.p.title = "Clear closed agents"
		broom.p.attrs = {["aria-label"]="Clear closed agents"}
		table.insert(tools, broom)
	end
	-- Tern's inbox is the panes with an unseen alert; the count is native, not a heuristic.
	local inbox_count = data.inbox_count or 0
	local bell_children = {icon("bell","cp-bell-icon")}
	if inbox_count > 0 then table.insert(bell_children, text("cp-bell-badge", tostring(inbox_count))) end
	local bell = el("button", "cp-bell" .. (if inbox_count > 0 then " cp-bell-unread" else ""), bell_children, nil, "inbox")
	bell.p.title = if inbox_count > 0 then tostring(inbox_count) .. " waiting in Tern's inbox" else "Tern needs you"
	bell.p.attrs = {["aria-label"]=bell.p.title}
	table.insert(tools, bell)
	local agents_section = {
		el("div", "cp-heading", {el("div","cp-heading-main",{text("", "Agents"), live}), el("div","cp-agent-header-tools",tools)}),
		pin_board,
	}
	table.insert(agents_section, el("div", "cp-agents", agents))
	-- Custom plugin shortcuts scroll in the row; built-in Tern blocks sit behind a separate grid trigger,
	-- and the add button is its own slot. Each built-in opens a tile in the hover card.
	local launcher_buttons = {}
	for i, shortcut in data.shortcuts or {} do
		table.insert(launcher_buttons, ui.button("", {
			icon=if shortcut.icon and shortcut.icon ~= "" then shortcut.icon else "plug", title=shortcut.label, aria=shortcut.label,
			variant="quiet",size="sm",actions={click="launch:" .. i},
		}))
	end
	-- The card is a few vertical categories side by side, each a stack of square icon tiles, so the menu
	-- reads as a grid rather than one long list.
	local group_names, group_tiles = {}, {}
	for _, entry in data.native_blocks or {} do
		local name = entry.group or "Blocks"
		if not group_tiles[name] then group_tiles[name] = {}; group_names[#group_names+1] = name end
		local tile = el("button", "cp-launcher-tile",
			{icon(entry.icon,"cp-launcher-tile-icon"), text("cp-launcher-tile-label", entry.label)}, nil, "launch-native:" .. entry.action)
		tile.p.title = entry.label
		tile.p.attrs = {["aria-label"]=entry.label}
		table.insert(group_tiles[name], tile)
	end
	local group_nodes = {}
	for _, name in group_names do
		table.insert(group_nodes, el("div", "cp-launcher-group", {
			text("cp-launcher-group-title", name),
			ui.el("div", {class="cp-launcher-group-items", key="launcher-" .. name}, group_tiles[name]),
		}))
	end
	local grid_trigger = el("button", "cp-launcher-grid-trigger", {icon("grip","cp-launcher-grid-icon")}, nil, "keep-focus")
	grid_trigger.p.title = "Built-in Tern blocks"
	grid_trigger.p.attrs = {["aria-label"]="Built-in Tern blocks"}
	local launchers = el("div", "cp-launchers", {
		ui.el("div", {class="cp-launchers-scroll", key="launchers"}, launcher_buttons),
		el("span", "cp-launcher-divider"),
		grid_trigger,
		el("span", "cp-launcher-divider"),
		ui.button("", {icon="plus",title="Add or remove shortcuts",aria="Add or remove shortcuts",variant="quiet",size="sm",actions={click="edit-shortcuts"}}),
		ui.el("div", {class="cp-launcher-card", key="launcher-card"},
			{ui.el("div", {class="cp-launcher-groups", key="launcher-groups"}, group_nodes)}),
	})

	if show_quotas and data.quota_state then table.insert(quota_nodes,text("cp-quota-state",data.quota_state)) end
	-- A downloaded Tern build waiting for a restart: an icon, not the native full-width button.
	local brand_tools = {}
	if data.update_ready then
		local update = el("button", "cp-tool cp-update", {icon("download","cp-update-icon")}, nil, "update")
		update.p.title = "Tern update ready · click to restart and update"
		update.p.attrs = {["aria-label"]="Tern update ready"}
		table.insert(brand_tools, update)
	end
	-- Hidden, the logo and its row go away to free the height; a ready Tern update keeps a bare row for its icon.
	local brand_children = if show_brand then {el("span","cp-switchboard-mark"), text("cp-brand-name", "Switchboard"),
		el("span","cp-brand-spacer")} else {el("span","cp-brand-spacer")}
	for _, node in brand_tools do table.insert(brand_children, node) end
	local brand_class = if show_brand or data.update_ready then "cp-brand" else "cp-brand cp-brand-hidden"
	local footer_children = {}
	if show_launchers then table.insert(footer_children, launchers) end
	-- Limits come from this computer's omp and provider logins; a VPS agent may use another account.
	local quotas_node = el("div", "cp-quotas", quota_nodes)
	quotas_node.p.title = "Provider limits for the accounts on this computer"
	table.insert(footer_children, el("div","cp-footer-bottom", {
		ui.button("",{icon="undo",title="Switch to the original Tern sidebar",aria="Switch to the original Tern sidebar",variant="quiet",size="sm",actions={click="restore"}}),
		quotas_node,
		ui.button("",{icon="sliders",title="Switchboard settings",aria="Switchboard settings",variant="quiet",size="sm",actions={click="settings"}}),
	}))
	local tree = el("div", "switchboard", {
		el("div", brand_class, brand_children),
		el("div", "cp-sections", {
			ui.node("split", {
				key="sections", role="switchboard.sections", grow=1, dir="col",
				sizes=section_sizes.read(data.section_sizes),
				min={"6lines","8lines"},
			}, {
				el("div", "cp-projects-section", projects_section),
				el("div", "cp-agents-section", agents_section),
			}),
		}),
		el("div", "cp-footer", footer_children),
		el("div","cp-quota-popovers",quota_popovers),
	},nil,"keep-focus")
	local settings_sheet = ".switchboard{--sb-top:" .. tostring(top_pad) .. "px;--sb-brand-left:" .. tostring(brand_left) .. "px;--sb-pad-x:" .. tostring(padding) .. "px;--sb-pad-y:" .. tostring(math.max(0, math.floor(padding / 2))) .. "px;--sb-card-pad:" .. tostring(math.max(2, padding) + SPACING[spacing][11]) .. "px;" .. spacing_vars(spacing) .. "}"
	local sheet = settings_sheet .. "\n" .. table.concat(quota_sheets,"\n") .. "\n" .. table.concat(park_sheets,"\n")
	if cache then root_memos[cache] = {sig=root_sig, tree=tree, sheet=sheet} end
	return tree, sheet
end

return M
