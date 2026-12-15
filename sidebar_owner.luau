local M = {}

M.TTL = 15000
M.HEARTBEAT = 4000

local PREFIX = "switchboard-owner|"

local seen = {}
local written = {}

function M.reset()
	seen = {}
	written = {}
end

local function rank(token)
	return string.match(tostring(token), "^(%a+)|") == "local" and 0 or 1
end

function M.token(kind, window_key, host_name, principal)
	local side = if kind == "local" then "local" else "remote"
	return table.concat({side, tostring(window_key or ""), tostring(host_name or ""), tostring(principal or "")}, "|")
end

function M.principal(host)
	local hops = host and host.identity and host.identity.hops
	if type(hops) == "table" and #hops > 0 then
		return tostring(hops[#hops].principal or "")
	end
	return tostring(host and host.address or "")
end

function M.fingerprint(signature)
	local h = 5381
	for i = 1, #signature, 11 do
		h = (h * 33 + string.byte(signature, i)) % 4294967296
	end
	return string.format("%x:%d", h, #signature)
end

function M.lease(writer, stamp, signature)
	return PREFIX .. tostring(stamp) .. "|" .. M.fingerprint(signature) .. "|" .. tostring(writer)
end

function M.read(about)
	if type(about) ~= "string" or string.sub(about, 1, #PREFIX) ~= PREFIX then return nil end
	local stamp, sig, writer = string.match(string.sub(about, #PREFIX + 1), "^([^|]*)|([^|]*)|(.*)$")
	if not writer or writer == "" then return nil end
	return {w = writer, t = stamp, s = sig}
end

function M.observe(pane, about, now)
	local lease = M.read(about)
	if not lease then
		seen[pane] = nil
		return nil, math.huge, nil
	end
	local stamp = tostring(lease.t or "")
	local prev = seen[pane]
	if not prev or prev.writer ~= lease.w or prev.stamp ~= stamp then
		seen[pane] = {writer = lease.w, stamp = stamp, at = now}
		return lease.w, 0, lease
	end
	return lease.w, now - prev.at, lease
end

function M.decide(me, other, age, ttl)
	ttl = ttl or M.TTL
	if not other or other == "" or other == me then return true end
	local mine, theirs = rank(me), rank(other)
	if mine ~= theirs then
		if mine < theirs then return true end
		return (age or math.huge) >= ttl
	end
	if tostring(me) < tostring(other) then return true end
	return (age or math.huge) >= ttl
end

function M.due(pane, now, heartbeat)
	local at = written[pane]
	return not at or now - at >= (heartbeat or M.HEARTBEAT)
end

function M.wrote(pane, now)
	written[pane] = now
end

function M.forget(pane)
	seen[pane] = nil
	written[pane] = nil
end

-- The pane to keep per tab among `panes`: the lowest id, so every window agrees.
function M.keepers(panes, tab_of)
	local keep = {}
	for _, pane in panes do
		local tab = tab_of[pane]
		if tab and (not keep[tab] or pane < keep[tab]) then keep[tab] = pane end
	end
	return keep
end

return M
