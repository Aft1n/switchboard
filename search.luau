-- Search: query terms, field scoring, local (live) rows and session-file rows.
local M = {}

local MAX_TERMS = 6
local TIER_ORDER = { open = 1, idle = 2, workspace = 3 }
local GROUPS = { open = "Open sessions", idle = "Idle sessions", workspace = "Workspaces", disk = "All sessions" }
local ICONS = { open = "loader", idle = "clock", workspace = "folder", disk = "search" }

local function basename(path)
	if type(path) ~= "string" or path == "" then return nil end
	path = string.gsub(path, "/+$", "")
	if path == "" then return nil end
	return string.match(path, "([^/]+)$")
end

local function nonempty(text)
	if type(text) == "string" and text ~= "" then return text end
	return nil
end

-- Days since 1970-01-01 for a UTC date (Hinnant's civil calendar inverse).
local function civil_days(year, month, day)
	if month <= 2 then year = year - 1 end
	local era = math.floor(year / 400)
	local yoe = year - era * 400
	local doy = math.floor((153 * (month + (if month > 2 then -3 else 9)) + 2) / 5) + day - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

local function epoch_of(stamp)
	if type(stamp) ~= "string" then return nil end
	local year, month, day, hour, minute, second = string.match(stamp, "(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
	if not year then return nil end
	return civil_days(tonumber(year), tonumber(month), tonumber(day)) * 86400
		+ tonumber(hour) * 3600 + tonumber(minute) * 60 + tonumber(second)
end

local function ago(stamp, now)
	local epoch = epoch_of(stamp)
	if not epoch then return nil end
	local days = math.floor((now - epoch) / 86400)
	if days <= 0 then return "today" end
	if days == 1 then return "1 day ago" end
	if days < 30 then return days .. " days ago" end
	return string.sub(stamp, 1, 10)
end

local function stable_sort(list, less)
	for index, item in list do item._seq = index end
	table.sort(list, function(a, b)
		if less(a, b) then return true end
		if less(b, a) then return false end
		return a._seq < b._seq
	end)
	for _, item in list do item._seq = nil end
	return list
end

function M.terms(query)
	local out, seen = {}, {}
	if type(query) ~= "string" then return out end
	for word in string.gmatch(string.lower(query), "[^%s]+") do
		if not seen[word] then
			seen[word] = true
			table.insert(out, word)
			if #out == MAX_TERMS then break end
		end
	end
	return out
end

function M.score(terms, fields)
	if type(terms) ~= "table" or type(fields) ~= "table" then return nil end
	if #terms == 0 then return 0 end
	local total = 0
	for _, term in terms do
		local needle = string.lower(term)
		if needle == "" then return nil end
		local best
		for _, field in fields do
			local text = type(field) == "table" and field.text or nil
			local hay = type(text) == "string" and string.lower(text) or nil
			if hay and hay ~= "" then
				local at = string.find(hay, needle, 1, true)
				if at then
					local weight = if type(field.weight) == "number" then field.weight else 1
					local value = weight
					local prev = if at > 1 then string.sub(hay, at - 1, at - 1) else ""
					if prev == "" or not string.match(prev, "[%w_]") then value = value + weight * 0.5 end
					if hay == needle then value = value + weight end
					if not best or value > best then best = value end
				end
			end
		end
		if not best then return nil end
		total = total + best
	end
	return total
end

local function fields_of(name, project, cwd, host)
	return {
		{ text = name, weight = 3 },
		{ text = project, weight = 2 },
		{ text = cwd, weight = 1 },
		{ text = host, weight = 1 },
	}
end

local function state_rank(item)
	if item.state == "waiting_input" then return 1 end
	if item.state == "working" then return 2 end
	return 3
end

function M.local_items(query, input)
	input = input or {}
	local terms = M.terms(query)
	local content_hits = type(input.content_hits) == "table" and input.content_hits or nil
	local out = {}
	local live_sessions, history_sessions = {}, {}

	for _, agent in input.agents or {} do
		if type(agent) == "table" then
			local session = nonempty(agent.session)
			if session then live_sessions[session] = true end
		end
	end

	local function keep(fields, session)
		local text_score = M.score(terms, fields)
		local content = nil
		if #terms > 0 and content_hits and session then content = content_hits[session] end
		if text_score == nil and content == nil then return nil end
		return (text_score or 0) + (content or 0)
	end

	for _, agent in input.agents or {} do
		if type(agent) == "table" then
			local state = agent.state
			local tier = if state == "working" or state == "waiting_input" then "open" else "idle"
			local name = nonempty(agent.name) or basename(agent.cwd) or "agent"
			local project = nonempty(agent.project)
			local host = type(agent.host) == "table" and nonempty(agent.host.name) or nil
			local session = nonempty(agent.session)
			local score = keep(fields_of(name, project, agent.cwd, host), session)
			if score then
				table.insert(out, {
					tier = tier, kind = "agent", label = name, detail = project or basename(agent.cwd) or "",
					score = score, pane = agent.pane, session = session, cwd = agent.cwd, host = host,
					state = state, name = name,
				})
			end
		end
	end

	local function add_history(entries)
		for _, entry in entries or {} do
			if type(entry) == "table" and entry.live ~= true then
				local session = nonempty(entry.session)
				if not (session and (live_sessions[session] or history_sessions[session])) then
					if session then history_sessions[session] = true end
					local name = nonempty(entry.name) or basename(entry.cwd) or "agent"
					local host = nonempty(entry.host)
					local score = keep(fields_of(name, entry.project, entry.cwd, host), session)
					if score then
						table.insert(out, {
							tier = "idle", kind = "history", label = name,
							detail = nonempty(entry.project) or basename(entry.cwd) or "", score = score,
							pane = entry.pane, session = session, cwd = entry.cwd, host = host, name = name,
						})
					end
				end
			end
		end
	end
	add_history(input.closed)
	add_history(input.pinned)

	for _, project in input.projects or {} do
		if type(project) == "table" then
			local name = project.name or ""
			local host = type(project.host) == "table" and nonempty(project.host.name) or nil
			local score = keep({ { text = name, weight = 3 }, { text = host, weight = 1 } }, nil)
			if score then
				table.insert(out, {
					tier = "workspace", kind = "workspace", label = name, detail = host or "workspace",
					score = score, project_id = project.id, name = name,
					pane = type(project.tabs) == "table" and type(project.tabs[1]) == "table" and project.tabs[1].pane or nil,
				})
			end
		end
	end

	stable_sort(out, function(a, b)
		local ta, tb = TIER_ORDER[a.tier], TIER_ORDER[b.tier]
		if ta ~= tb then return ta < tb end
		if a.score ~= b.score then return a.score > b.score end
		local ra, rb = state_rank(a), state_rank(b)
		if ra ~= rb then return ra < rb end
		return (a.name or a.label) < (b.name or b.label)
	end)
	return out
end

function M.count_argv(bin, term, root)
	local name = basename(string.gsub(tostring(bin), "\\", "/")) or tostring(bin)
	if name == "rg" then
		return { bin, "-c", "-i", "-F", "--no-messages", "--max-depth", "2", "-g", "*.jsonl", "-e", term, "--", root }
	end
	return { bin, "-rciF", "--include=*.jsonl", "-e", term, "--", root }
end

function M.parse_counts(stdout, root)
	local out = {}
	if type(stdout) ~= "string" then return out end
	local prefix = type(root) == "string" and string.gsub(root, "/+$", "") or ""
	for line in string.gmatch(stdout .. "\n", "([^\n]*)\n") do
		local path, count = string.match(line, "^(.+):(%d+)$")
		if path and count and string.match(path, "%.jsonl$") then
			local total = tonumber(count)
			if total and total > 0 then
				local rel = path
				if prefix ~= "" and string.sub(path, 1, #prefix + 1) == prefix .. "/" then
					rel = string.sub(path, #prefix + 2)
				end
				rel = (string.gsub(rel, "^%./", ""))
				local parts, hidden = {}, false
				for part in string.gmatch(rel, "[^/]+") do
					if string.sub(part, 1, 1) == "." then hidden = true end
					table.insert(parts, part)
				end
				if not hidden and #parts <= 2 and #parts >= 1 then out[path] = total end
			end
		end
	end
	return out
end

function M.path_info(path)
	local name = basename(path)
	if not name then return {} end
	local year, month, day, hour, minute, second, millis, id =
		string.match(name, "(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d)%-(%d%d)%-(%d%d)%-(%d%d%d)Z_([%w%-]+)%.jsonl$")
	if not id then return {} end
	return { id = id, started = string.format("%s-%s-%sT%s:%s:%s.%sZ", year, month, day, hour, minute, second, millis) }
end

function M.session_header(text, decode)
	local out = {}
	if type(text) ~= "string" or type(decode) ~= "function" then return out end
	local start = 1
	-- Only complete lines: a clipped tail is not a JSON object.
	for _ = 1, 2 do
		local stop = string.find(text, "\n", start, true)
		if not stop then break end
		local line = string.sub(text, start, stop - 1)
		start = stop + 1
		local ok, value = pcall(decode, line)
		if ok and type(value) == "table" then
			if type(value.title) == "string" then out.title = value.title end
			if type(value.cwd) == "string" then out.cwd = value.cwd end
			if type(value.id) == "string" then out.id = value.id end
			if type(value.updatedAt) == "string" then out.updated = value.updatedAt end
		end
	end
	return out
end

local function ranked(counts)
	if type(counts) ~= "table" then return {} end
	local first = counts[1]
	if type(first) ~= "table" then return {} end
	local out = {}
	for path in first do
		local score, present = 0, true
		for _, map in counts do
			local count = type(map) == "table" and map[path] or nil
			if type(count) ~= "number" or count <= 0 then
				present = false
				break
			end
			score = score + math.log(1 + count)
		end
		if present then table.insert(out, { path = path, score = score }) end
	end
	return out
end

local function truncate(list, limit)
	if type(limit) == "number" and #list > limit then
		for index = #list, limit + 1, -1 do
			table.remove(list, index)
		end
	end
	return list
end

function M.disk_candidates(counts, limit)
	local entries = ranked(counts)
	for _, entry in entries do
		entry.started = epoch_of(M.path_info(entry.path).started) or 0
	end
	table.sort(entries, function(a, b)
		if a.score ~= b.score then return a.score > b.score end
		if a.started ~= b.started then return a.started > b.started end
		return a.path > b.path
	end)
	truncate(entries, limit)
	local out = {}
	for _, entry in entries do table.insert(out, entry.path) end
	return out
end

function M.disk_hits(counts)
	local out = {}
	for _, entry in ranked(counts) do
		local id = M.path_info(entry.path).id
		if id then
			local best = out[id]
			if not best or entry.score > best then out[id] = entry.score end
		end
	end
	return out
end

function M.disk_items(counts, headers, exclude, limit)
	headers = headers or {}
	exclude = exclude or {}
	local now = os.time()
	local entries = {}
	for _, entry in ranked(counts) do
		local info = M.path_info(entry.path)
		local header = type(headers[entry.path]) == "table" and headers[entry.path] or {}
		local id = nonempty(header.id) or info.id
		if not (id and exclude[id]) then
			entry.id, entry.header, entry.info = id, header, info
			entry.rec = epoch_of(header.updated) or epoch_of(info.started) or 0
			table.insert(entries, entry)
		end
	end
	table.sort(entries, function(a, b)
		if a.score ~= b.score then return a.score > b.score end
		if a.rec ~= b.rec then return a.rec > b.rec end
		return a.path > b.path
	end)
	truncate(entries, limit)
	local out = {}
	for _, entry in entries do
		local header, info = entry.header, entry.info
		local folder = nonempty(basename(header.cwd)) or basename(string.match(entry.path, "(.+)/[^/]+$") or "") or ""
		local label = nonempty(header.title) or folder or entry.id or entry.path
		local date = ago(header.updated or info.started, now)
		local detail = folder
		if date then detail = folder ~= "" and (folder .. " · " .. date) or date end
		table.insert(out, {
			tier = "disk", kind = "disk", label = label, detail = detail, score = entry.score,
			session = entry.id, cwd = header.cwd, path = entry.path,
		})
	end
	return out
end

function M.pick_items(local_items, disk_items)
	local out = {}
	local function add(items)
		for _, item in items or {} do
			local group = GROUPS[item.tier]
			if group then
				local copy = {}
				for key, value in item do copy[key] = value end
				copy.group = group
				copy.icon = ICONS[item.tier]
				table.insert(out, copy)
			end
		end
	end
	add(local_items)
	add(disk_items)
	return out
end

return M
