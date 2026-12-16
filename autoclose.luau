-- Auto-close policy for idle agent tabs. Pure: every time comes from the caller.
local M = {}

local HOUR_MS = 3600000
local DAY_MS = 24 * HOUR_MS
local REFRESH_MS = 5 * 60 * 1000
local PRUNE_MS = 30 * DAY_MS

M.DEFAULT_HOURS = 72
M.CHOICES = {
	{ hours = 0, label = "Off", detail = "Never close idle agent tabs" },
	{ hours = 12, label = "12 hours" },
	{ hours = 24, label = "1 day" },
	{ hours = 72, label = "3 days", detail = "Default" },
	{ hours = 168, label = "1 week" },
}

function M.hours(settings)
	if type(settings) ~= "table" then return M.DEFAULT_HOURS end
	local value = settings.auto_close_hours
	if type(value) ~= "number" or value ~= value or value < 0 then return M.DEFAULT_HOURS end
	if value == 0 then return 0 end
	return math.min(value, 24 * 365)
end

function M.describe(hours)
	if hours == 0 then return "Off" end
	for _, choice in M.CHOICES do
		if choice.hours == hours then return choice.label end
	end
	if hours % 24 == 0 then return tostring(hours // 24) .. " days" end
	return tostring(hours) .. " hours"
end

-- Records last-active times; returns true when a write is worth persisting.
function M.observe(store, agents, focus_pane, now)
	local dirty = false
	local live = {}
	for _, agent in agents do
		live[agent.key] = true
		local last = store[agent.key]
		local active = agent.state == "working"
			or agent.state == "waiting_input"
			or (focus_pane ~= nil and agent.pane == focus_pane)
		if last == nil then
			store[agent.key] = now
			dirty = true
		elseif active and now > last then
			store[agent.key] = now
			if now - last > REFRESH_MS then dirty = true end
		end
	end
	local stale = {}
	for key, last in store do
		if not live[key] and now - last > PRUNE_MS then table.insert(stale, key) end
	end
	for _, key in stale do
		store[key] = nil
		dirty = true
	end
	return dirty
end

-- A single pass closes at most three panes so old tabs drain gradually.
function M.due(store, agents, now, hours)
	if hours <= 0 then return {} end
	local threshold = hours * HOUR_MS
	local candidates = {}
	for index, agent in agents do
		local last = store[agent.key]
		if
			last ~= nil
			and (agent.state == "idle" or agent.state == "done")
			and not agent.pinned
			and not agent.synthetic
			and not agent.protected
			and now - last >= threshold
		then
			table.insert(candidates, { pane = agent.pane, at = last, index = index })
		end
	end
	table.sort(candidates, function(a, b)
		if a.at ~= b.at then return a.at < b.at end
		return a.index < b.index
	end)
	local out = {}
	for i = 1, math.min(#candidates, 3) do out[i] = candidates[i].pane end
	return out
end

return M
