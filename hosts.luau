-- Host reachability, display text and cross-host activity tallies for the sidebar.
-- Pure: takes the tables `cx.hosts:list()` and the agent list give, so specs need no Tern.
local M = {}

local WAITING = {connecting = true, reconnecting = true, stalled = true}

-- "ok" connected, "wait" on its way (connecting, reconnecting, stalled),
-- "verify" needs the user to trust a host key, "down" failed or gone.
function M.reach(host)
	if type(host) ~= "table" then return "ok" end
	local state = host.state
	if state == "connected" then return "ok" end
	if WAITING[state] then return "wait" end
	if state == "verify" then return "verify" end
	return "down"
end

function M.reachable(host)
	return M.reach(host) == "ok"
end

-- Why a host cannot be used, in a sentence a toast or tooltip can carry.
function M.reason(host)
	local state = type(host) == "table" and host.state or "failed"
	local detail = type(host) == "table" and host.detail or nil
	detail = if type(detail) == "table" then detail else {}
	if state == "connected" then return "Connected" end
	if state == "connecting" then return "Connecting…" end
	if state == "reconnecting" then
		return if type(detail.attempt) == "number" then "Reconnecting · attempt " .. tostring(detail.attempt) else "Reconnecting…"
	end
	if state == "stalled" then return "Not responding · waiting for the connection" end
	if state == "verify" then
		return if type(detail.fingerprint) == "string" and detail.fingerprint ~= ""
			then "Verify the host key " .. detail.fingerprint .. " in Tern’s host controls"
			else "Verify the host key in Tern’s host controls"
	end
	return if type(detail.error) == "string" and detail.error ~= "" then "Connection failed · " .. detail.error else "Connection failed"
end

-- Round-trip time of a reachable remote host, e.g. "12 ms"; nil when unknown or local.
function M.rtt(host)
	if type(host) ~= "table" or host.kind ~= "remote" or M.reach(host) ~= "ok" then return nil end
	if type(host.rtt_ms) ~= "number" or host.rtt_ms < 0 then return nil end
	return string.format("%d ms", math.floor(host.rtt_ms + 0.5))
end

-- Other hosts' activity, so work on a VPS is visible without switching to it. A host appears when
-- it has agents or cannot be reached; busy hosts first, then by name. Counts cover reachable
-- hosts only: an unreachable host's agents carry stale states.
function M.others(hosts, agents, current_id)
	local out, by_id = {}, {}
	for _, host in hosts or {} do
		if host.id ~= current_id and not by_id[host.id] then
			local entry = {host = host, reach = M.reach(host), working = 0, waiting = 0, total = 0}
			by_id[host.id] = entry
			table.insert(out, entry)
		end
	end
	for _, agent in agents or {} do
		local host = agent.host
		local entry = host and by_id[host.id]
		if entry then
			entry.total += 1
			if entry.reach == "ok" then
				if agent.state == "working" then entry.working += 1
				elseif agent.state == "waiting_input" then entry.waiting += 1 end
			end
		end
	end
	local shown = {}
	for _, entry in out do
		if entry.total > 0 or entry.reach ~= "ok" then table.insert(shown, entry) end
	end
	table.sort(shown, function(a, b)
		local busy_a, busy_b = a.waiting + a.working, b.waiting + b.working
		if (busy_a > 0) ~= (busy_b > 0) then return busy_a > 0 end
		return tostring(a.host.name) < tostring(b.host.name)
	end)
	return shown
end

-- One line for an entry of `others`: the problem, or what its agents are doing.
function M.summary(entry)
	if entry.reach ~= "ok" then return M.reason(entry.host) end
	local parts = {}
	if entry.waiting > 0 then table.insert(parts, tostring(entry.waiting) .. " needs input") end
	if entry.working > 0 then table.insert(parts, tostring(entry.working) .. " running") end
	if #parts == 0 then return tostring(entry.total) .. (if entry.total == 1 then " agent idle" else " agents idle") end
	return table.concat(parts, " · ")
end

return M
