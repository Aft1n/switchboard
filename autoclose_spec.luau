local auto = require("./autoclose")

local HOUR = 3600000
local DAY = 24 * HOUR
local MIN = 60000

local function eq(a, b, msg)
	assert(a == b, (msg and msg .. ": " or "") .. tostring(a) .. " ~= " .. tostring(b))
end

local function same(list, expected, msg)
	assert(#list == #expected, (msg or "") .. ": length " .. #list .. " ~= " .. #expected)
	for i = 1, #expected do
		assert(list[i] == expected[i], (msg or "") .. ": [" .. i .. "] " .. tostring(list[i]) .. " ~= " .. tostring(expected[i]))
	end
end

-- hours: defaults for missing or invalid settings, 0 is off, capped
eq(auto.hours(nil), 72, "nil settings")
eq(auto.hours({}), 72, "missing key")
eq(auto.hours({ auto_close_hours = "24" }), 72, "string")
eq(auto.hours({ auto_close_hours = false }), 72, "boolean")
eq(auto.hours({ auto_close_hours = -5 }), 72, "negative")
eq(auto.hours({ auto_close_hours = 0 / 0 }), 72, "nan")
eq(auto.hours({ auto_close_hours = 0 }), 0, "zero is off")
eq(auto.hours({ auto_close_hours = 36 }), 36, "value")
eq(auto.hours({ auto_close_hours = 24 * 365 + 1 }), 24 * 365, "capped")
eq(auto.hours({ auto_close_hours = math.huge }), 24 * 365, "infinity capped")

-- describe: all choices, custom values
eq(auto.describe(0), "Off", "zero")
for _, choice in auto.CHOICES do eq(auto.describe(choice.hours), choice.label, "choice " .. choice.hours) end
eq(auto.describe(36), "36 hours", "36h")
eq(auto.describe(48), "2 days", "48h")
eq(auto.describe(120), "5 days", "120h")
eq(auto.describe(24 * 365), "365 days", "cap days")

-- observe: first sight creates an entry, never closes, no due
local store = {}
same(auto.due(store, { { key = "a", pane = 1, state = "idle" } }, 0, 72), {}, "nothing before observed")
eq(auto.observe(store, { { key = "a", pane = 1, state = "idle" } }, nil, 1000), true, "new entry dirty")
eq(store.a, 1000, "new entry stamped")
same(auto.due(store, { { key = "a", pane = 1, state = "idle" } }, 1000, 72), {}, "first sight not due")

-- observe: idle agent not focused is left alone; working refreshes
store = { a = 1000 }
auto.observe(store, { { key = "a", pane = 1, state = "idle" } }, 5, 2000)
eq(store.a, 1000, "idle untouched")
local REFRESH = 5 * MIN
eq(auto.observe(store, { { key = "a", pane = 1, state = "working" } }, nil, 2000), false, "sub-5min refresh throttled")
eq(store.a, 2000, "working refreshed in memory")
eq(auto.observe(store, { { key = "a", pane = 1, state = "working" } }, nil, 2000 + REFRESH), false, "exactly 5min throttled")
eq(store.a, 2000 + REFRESH, "updated despite throttle")
eq(auto.observe(store, { { key = "a", pane = 1, state = "working" } }, nil, 2000 + 2 * REFRESH + 1), true, "over 5min dirty")
eq(store.a, 2000 + 2 * REFRESH + 1, "stamped")

-- observe: waiting_input and focused idle also refresh
store = { a = 1000, b = 1000 }
auto.observe(store, { { key = "a", pane = 1, state = "waiting_input" }, { key = "b", pane = 2, state = "idle" } }, 2, 90 * MIN)
eq(store.a, 90 * MIN, "waiting refreshed")
eq(store.b, 90 * MIN, "focused refreshed")

-- observe: monotonic, never goes backwards
store = { a = 5000 }
eq(auto.observe(store, { { key = "a", pane = 1, state = "working" } }, nil, 5000 - 10 * MIN), false, "backwards write")
eq(store.a, 5000, "kept newest")

-- observe: prune only absent and older than 30 days
store = { gone_old = 0, gone_new = 31 * DAY - 1, kept = 0 }
auto.observe(store, { { key = "kept", pane = 1, state = "idle" } }, nil, 31 * DAY)
eq(store.gone_old, nil, "old absent pruned")
eq(store.gone_new, 31 * DAY - 1, "recent absent kept")
eq(store.kept, 0, "present old kept")
store = { gone_old = 0 }
eq(auto.observe(store, {}, nil, 31 * DAY), true, "prune reports dirty")
eq(store.gone_old, nil, "absent pruned")
store = { gone_new = 31 * DAY }
eq(auto.observe(store, {}, nil, 31 * DAY), false, "nothing pruned")
eq(store.gone_new, 31 * DAY, "not pruned at exactly 30 days")

-- due: exclusions
local now = 100 * DAY
local agents = {
	{ key = "idle", pane = 10, state = "idle" },
	{ key = "done", pane = 11, state = "done" },
	{ key = "work", pane = 12, state = "working" },
	{ key = "wait", pane = 13, state = "waiting_input" },
	{ key = "pin", pane = 14, state = "idle", pinned = true },
	{ key = "syn", pane = 15, state = "idle", synthetic = true },
	{ key = "prot", pane = 16, state = "idle", protected = true },
	{ key = "fresh", pane = 17, state = "idle" },
	{ key = "unk", pane = 18, state = "idle" },
}
local s = {
	idle = now - 72 * HOUR,
	done = now - 72 * HOUR,
	work = now - 72 * HOUR,
	wait = now - 72 * HOUR,
	pin = now - 72 * HOUR,
	syn = now - 72 * HOUR,
	prot = now - 72 * HOUR,
	fresh = now - 72 * HOUR + 1,
}
same(auto.due(s, agents, now, 72), { 10, 11 }, "excluded states and flags")
same(auto.due(s, agents, now, 0), {}, "off closes nothing")
same(auto.due(s, agents, now - 72 * HOUR - 1, 72), {}, "not yet due before threshold")

-- due: oldest first, then input order, capped at three
local many = {
	{ key = "c", pane = 3, state = "idle" },
	{ key = "a", pane = 1, state = "done" },
	{ key = "b", pane = 2, state = "idle" },
	{ key = "d", pane = 4, state = "idle" },
	{ key = "e", pane = 5, state = "idle" },
}
s = {
	c = now - 100 * HOUR,
	a = now - 200 * HOUR,
	b = now - 100 * HOUR,
	d = now - 72 * HOUR,
	e = now - 300 * HOUR,
}
same(auto.due(s, many, now, 72), { 5, 1, 3 }, "oldest first, cap three")
same(auto.due(s, { { key = "c", pane = 3, state = "idle" }, { key = "b", pane = 2, state = "idle" } }, now, 72), { 3, 2 }, "ties keep input order")
same(auto.due(s, { { key = "d", pane = 4, state = "idle" } }, now, 72), { 4 }, "exactly at threshold is due")

print("autoclose checks passed")
return true
