-- Best-effort detection of coding harnesses (Claude Code, Codex, pi, ...) that run as
-- plain terminal panes. Local panes are found by a process scan; remote panes by title.
local paths=require("./paths")
local M = {}

local NAMES = {
	claude="Claude Code", codex="Codex", pi="pi", opencode="OpenCode", opencode2="OpenCode 2", grok="Grok Build",
	gemini="Gemini CLI", aider="Aider", amp="Amp", goose="Goose", crush="Crush", droid="Droid",
	["cursor-agent"]="Cursor Agent", kimi="Kimi", qwen="Qwen Code",
	agy="Antigravity", antigravity="Antigravity", copilot="Copilot", vibe="Vibe",
}
-- Tern's built-in brand icons; harnesses without one get a monogram or a generic mark in the view.
M.ICONS = {
	claude="provider-anthropic", codex="provider-openai-codex", opencode="provider-opencode", opencode2="provider-opencode",
	grok="provider-xai", gemini="provider-google-gemini-cli", ["cursor-agent"]="provider-cursor",
	kimi="provider-kimi-code", qwen="provider-qwen-portal",
	agy="provider-google-antigravity", antigravity="provider-google-antigravity",
	copilot="provider-github-copilot", vibe="provider-mistral",
}
M.MONOGRAMS = {pi="π"}
local SHELLS = {zsh=true, bash=true, fish=true, sh=true, pwsh=true, cmd=true}
local PROMPTS = {"Enter to confirm", "Yes, I trust this folder", "No, exit", "Do you want to",
	"(y/n)", "(Y/n)", "[y/N]", "[Y/n]", "Press enter to continue", "Esc to cancel"}
local BRAILLE = "\226[\160-\163][\128-\191]"
-- A screen that changed this recently counts as running; reads are only a few seconds apart.
local RUNNING_MS = 2500

-- Prints "<pane> <harness>" for each harness process. The harness is argv[0] (or argv[1]
-- under node/bun/python) by basename; its pane is the nearest ancestor, itself included,
-- whose environment has TERN_PANE. Only argv tokens are checked for exclusions, since the
-- environment follows the command on the same line.
M.SCAN = [==[
/bin/ps -Eww -ax -o pid=,ppid=,command= | awk '
BEGIN {
  n = split("claude codex pi opencode opencode2 grok gemini aider amp goose crush droid cursor-agent kimi qwen agy antigravity", names, " ")
  for (i = 1; i <= n; i++) H[names[i]] = 1
  R["node"] = 1; R["bun"] = 1; R["python"] = 1; R["python3"] = 1
}
{
  pid = $1; pp[pid] = $2
  if (match($0, /TERN_PANE=[0-9]+/)) pn[pid] = substr($0, RSTART + 10, RLENGTH - 10)
  a = $3; sub(".*/", "", a)
  b = $4; sub(".*/", "", b)
  k = ""
  if (a in H) k = a
  else if ((a in R) && (b in H)) k = b
  args = $3 " " $4 " " $5 " " $6
  if (k != "" && $2 != 1 && args !~ /app-server|mcp|--acp|serve/) hk[pid] = k
}
END {
  for (p in hk) {
    q = p; pane = ""
    for (d = 0; d < 40 && q != "" && q != "0"; d++) {
      if (q in pn) { pane = pn[q]; break }
      q = pp[q]
    }
    if (pane != "" && !(pane in done)) { done[pane] = 1; print pane, hk[p] }
  }
}'
]==]

function M.parse_scan(stdout)
	local found = {}
	for pane, key in string.gmatch(stdout, "(%d+) (%S+)") do
		if NAMES[key] then found[tonumber(pane)] = key end
	end
	return found
end

function M.label(key)
	return NAMES[key] or "Agent"
end

local function command_name(line)
	local word = string.match(line or "", "^%s*(%S+)")
	return if word then paths.filename(word) else nil
end

-- Remote panes have no process scan: the running command or a harness-specific title marks them.
function M.classify_title(title, running_line)
	local word = command_name(running_line)
	if word and NAMES[word] then return word end
	title = title or ""
	word = command_name(title)
	if word and NAMES[word] then return word end
	if string.sub(title, 1, #"π - ") == "π - " then return "pi" end
	if string.find(title, "^OpenCode") or string.sub(title, 1, #"OC | ") == "OC | " then return "opencode" end
	if string.find(title, "Claude", 1, true) and (string.find(title, "✳", 1, true) or string.find(title, BRAILLE)) then
		return "claude"
	end
	return nil
end

-- Banner or placeholder text a harness prints. A remote pane has no process scan and its title
-- may say nothing, so a screen read is the other evidence. Specific phrases only: a miss leaves
-- the pane a plain terminal, a false hit would invent an agent.
local SCREEN_SIGNS = {
	{"claude", "Welcome to Claude Code"}, {"claude", "Claude Code v"},
	{"codex", "OpenAI Codex"},
	{"gemini", "Type your message or @path/to/file"},
	{"agy", "Antigravity CLI"},
}

-- Harness key for a screen's text, or nil.
function M.classify_screen(text)
	if type(text) ~= "string" or text == "" then return nil end
	for _, sign in SCREEN_SIGNS do
		if string.find(text, sign[2], 1, true) then return sign[1] end
	end
	if string.find(text, "Aider v%d") then return "aider" end
	return nil
end

-- Strips harness glyphs; a shell, prompt, or bare directory title is not a name, so it
-- falls back to the harness label.
function M.clean_title(title, key, cwd)
	local name = title or ""
	name = string.gsub(name, "^" .. BRAILLE .. "%s*", "")
	name = string.gsub(name, "^✳%s*", "")
	name = string.gsub(name, "^π %- ", "")
	name = string.gsub(name, "^OC | ", "")
	name = string.match(name, "^%s*(.-)%s*$")
	local base = if cwd then paths.basename(cwd) else nil
	if name == "" or SHELLS[name] or name == key or name == NAMES[key] or name == base
		or string.find(name, "@", 1, true) then
		return M.label(key)
	end
	return name
end

function M.needs_input(text)
	for _, prompt in PROMPTS do
		if string.find(text, prompt, 1, true) then return true end
	end
	return false
end

-- Harness key behind a Tern ACP chat (`tern acp <cli> ...` or `command ... acp --typed=<cli>`).
-- Returns nil for plain harness TUIs and non-agent commands so they keep their existing path.
local ACP_KEYS = {agy="agy", antigravity="agy", claude="claude", codex="codex", copilot="copilot", vibe="vibe", opencode="opencode", opencode2="opencode"}
local function acp_from_text(text)
	if type(text) ~= "string" then return nil end
	local cli = string.match(text, "acp%s+%-%-typed=([%w%-]+)")
		or string.match(text, "acp%s+([%w%-]+)")
		or string.match(text, "acp%.([%w%-]+)")
	if not cli then return nil end
	cli = string.match(cli, "([^/\\]+)$") or cli
	return ACP_KEYS[cli]
end

function M.acp_key(info, pane)
	if type(info) ~= "table" then return nil end
	local from_cmd = acp_from_text(info.command) or acp_from_text(info.agent_command)
	if from_cmd then return from_cmd end
	if pane and type(pane.program) == "string" then
		local prog = paths.filename(pane.program)
		if prog == "tern" then return acp_from_text("acp " .. (info.command or "")) end
	end
	return nil
end

local ACP_TITLES = {
	["Antigravity"]="agy", ["Claude Code"]="claude", ["Claude"]="claude", ["Codex"]="codex",
	["GitHub Copilot"]="copilot", ["Copilot"]="copilot", ["Mistral Vibe"]="vibe", ["Vibe"]="vibe",
	["OpenCode"]="opencode", ["Opencode"]="opencode",
}
-- Non-OMP TSP chat surfaces with id == "acp" are Tern ACP chats, including ones launched
-- by typing `agy` inside a shell (where cx.agents:list reports program="zsh", command=nil).
function M.acp_surface_key(surface, info)
	if type(surface) ~= "table" or type(surface.surface) ~= "table" then return nil end
	if surface.surface.id ~= "acp" then return nil end
	if type(info) == "table" and info.omp_session_file then return nil end
	return ACP_TITLES[tostring(surface.surface.title or "")] or nil
end

-- Extracts a title from a plain-text prop (Tern uses `text` or `spans` on `text`/`md` nodes).
local function node_text(p)
	if type(p.text) == "string" and p.text ~= "" then return p.text end
	if type(p.spans) == "table" then
		local parts = {}
		for _, s in p.spans do if type(s) == "table" and type(s.t) == "string" then table.insert(parts, s.t) end end
		return table.concat(parts)
	end
	return ""
end

local TOOL_CANON = {
	shell="bash", run_command="bash", exec="bash", exec_command="bash",
	read_file="read", write_file="write", write_to_file="write", edit_file="edit", apply_patch="edit",
	grep_search="grep", search_web="web_search", websearch="web_search", web_search="web_search",
	fetch="fetch", webfetch="fetch", todowrite="todo", todo_write="todo",
}
local TOOL_NAMES = {bash="Bash", read="Read", edit="Edit", write="Write", grep="Grep", glob="Glob",
	web_search="Search", fetch="Fetch", todo="Todo", task="Task"}

-- Reads an ACP chat TSP surface tree (`cx.session:surface` or `read.surface`) into
-- progress.sample's messages format: {role="user"|"assistant", text, tools={{name,target,intent,status}}}.
-- Only k="tool" nodes and direct user/assistant message bodies count; nested code/ansi inside a tool is skipped.
function M.surface_messages(root)
	local messages = {}
	local current_todo
	local function walk(node, inside_tool)
		if type(node) ~= "table" then return end
		if node.k == "tool" then
			local p = node.p or {}
			local name = p.name or p.title or "tool"
			local canon = TOOL_CANON[name] or tostring(name):lower()
			local target = (type(p.command) == "string" and p.command ~= "" and p.command)
				or (type(p.target) == "string" and p.target ~= "" and p.target) or p.title or ""
			local intent = (type(p.intent) == "string" and p.intent ~= "" and p.intent) or p.title or ""
			local st = p.status
			if st == "ask" or st == "pending" then st = "running" end
			if st == "cancelled" then st = "done" end
			local last = messages[#messages]
			if not last or last.role ~= "assistant" or last.tools_open == false then
				last = {role="assistant", text="", tools={}}
				table.insert(messages, last)
			end
			last.tools_open = true
			table.insert(last.tools, {name=canon, title=TOOL_NAMES[canon] or name, intent=intent, target=target, status=st})
			return -- do not descend into tool children (command/output code blocks)
		end
		local p = node.p or {}
		local role = p.role
		if role == "omp.user" then
			local parts = {}
			local function collect_text(n)
				if type(n) ~= "table" then return end
				if n.k == "md" or n.k == "text" then
					local r = (n.p or {}).role
					if r ~= "omp.user.time" and r ~= "omp.user.tool" and (n.p or {}).key ~= "time" and (n.p or {}).key ~= "tools" then
						local t = node_text(n.p or {})
						if t ~= "" then table.insert(parts, t) end
					end
					return
				end
				if (n.p or {}).role == "omp.user.tools" then return end
				for _, c in n.c or {} do collect_text(c) end
			end
			for _, c in node.c or {} do collect_text(c) end
			local text = table.concat(parts, "\n")
			if text ~= "" then table.insert(messages, {role="user", text=text}) end
			return
		end
		if node.k == "checklist" and type(p.phases) == "table" then
			local done, total = 0, 0
			for _, ph in p.phases do
				for _, it in ph.items or {} do
					total += 1
					if it.status == "done" or it.status == "dropped" then done += 1 end
				end
			end
			if total > 0 then current_todo = {done=done, total=total} end
			return
		end
		for _, c in node.c or {} do walk(c, inside_tool) end
	end
	local main = type(root.main) == "table" and root.main or root
	walk(main, false)
	for _, m in messages do m.tools_open = nil end
	return messages, current_todo
end

-- `prev` is the last record for the pane ({text, changed_at, state}). A screen counts as
-- running while its text keeps changing; a first sight is idle until it changes.
function M.state(prev, text, now)
	local changed_at = -math.huge
	if prev then changed_at = if prev.text == text then prev.changed_at else now end
	local state = "idle"
	if M.needs_input(text) then state = "waiting_input"
	elseif now - changed_at < RUNNING_MS then state = "working" end
	return {text=text, changed_at=changed_at, state=state}
end

return M
