local search = require("./search")

local function eq(actual, expected, msg)
	assert(actual == expected, (msg and (msg .. ": ") or "") .. tostring(actual) .. " ~= " .. tostring(expected))
end

local function close(actual, expected, msg)
	assert(math.abs(actual - expected) < 1e-9, (msg and (msg .. ": ") or "") .. tostring(actual) .. " ~= " .. tostring(expected))
end

local function labels(items)
	local out = {}
	for _, item in items do table.insert(out, item.label) end
	return table.concat(out, "|")
end

-- terms
eq(#search.terms("  Postgres  postgres MIGRATION "), 2)
eq(search.terms("  Postgres  postgres MIGRATION ")[1], "postgres")
eq(table.concat(search.terms("a b c d e f g h"), "|"), "a|b|c|d|e|f")
eq(#search.terms(""), 0)
eq(#search.terms("   "), 0)

-- score: every term must match, case-insensitively, across fields
local title = { { text = "Postgres Migration", weight = 3 } }
assert(search.score({ "postgres", "migration" }, title) ~= nil, "AND across one field")
assert(search.score({ "MIGRATION" }, title) ~= nil, "terms are matched case-insensitively")
eq(search.score({ "postgres", "mysql" }, title), nil, "one missing term rejects the row")
assert(search.score({ "postgres", "flow" }, { { text = "Postgres", weight = 3 }, { text = "flow", weight = 2 } }) ~= nil,
	"terms may match different fields")
eq(search.score({}, title), 0)
eq(search.score({ "zzz" }, title), nil)

-- ranking prefers the name field over detail text
local name_hit = search.score({ "auth" }, { { text = "auth", weight = 3 }, { text = "x", weight = 1 } })
local detail_hit = search.score({ "auth" }, { { text = "fix auth flow", weight = 1 } })
assert(name_hit > detail_hit, "name match outranks detail match")
local mid = search.score({ "auth" }, { { text = "unauth", weight = 1 } })
local word_start = search.score({ "auth" }, { { text = "auth flow", weight = 1 } })
assert(word_start > mid, "word-start match beats a mid-word match")

local s1, s2, s9 = "s1", "s2", "s9"
local agents = {
	{ pane = 1, name = "Zed", state = "waiting_input", session = s1, cwd = "/w/zed" },
	{ pane = 2, name = "Abe", state = "working", session = s2, cwd = "/w/abe" },
	{ pane = 3, name = "Idle", state = "idle", session = "s3", cwd = "/w/idle" },
}
local input = {
	agents = agents,
	closed = {
		{ pane = 4, name = "Old", session = "s4", cwd = "/w/old", live = false },
		{ pane = 5, name = "Ghost", session = s2, cwd = "/w/ghost", live = false },
	},
	pinned = { { pane = 6, name = "Pin", session = "s5", cwd = "/w/pin" } },
	projects = { { id = 7, name = "Gamma", current = true, tabs = {} } },
}
local items = search.local_items("", input)
eq(#items, 6, "live+closed+pinned+workspace")
eq(labels(items), "Zed|Abe|Idle|Old|Pin|Gamma", "tier order, waiting_input before working, then live-vs-history dedupe")
eq(items[1].tier, "open")
eq(items[2].tier, "open")
eq(items[3].tier, "idle")
eq(items[6].tier, "workspace")
eq(items[6].project_id, 7)
eq(items[1].pane, 1)
eq(items[1].kind, "agent")
eq(items[4].kind, "history")

eq(#search.local_items("old", input), 1)
eq(search.local_items("old", input)[1].label, "Old")
eq(#search.local_items("ABE", input), 1, "query is case-insensitive")
eq(#search.local_items("zzz", input), 0)

-- content hits include a session whose text does not match; empty query ignores them
local hit = search.local_items("postgres", { agents = { agents[2] }, content_hits = { [s2] = 5 } })
eq(#hit, 1)
eq(hit[1].score, 5)
eq(hit[1].tier, "open")
local idle_hit = search.local_items("postgres", { closed = { { pane = 9, name = "Old", session = s9, cwd = "/w/old" } }, content_hits = { [s9] = 2 } })
eq(#idle_hit, 1)
eq(idle_hit[1].tier, "idle")
eq(idle_hit[1].score, 2)
local browse = search.local_items("", { agents = { agents[2] }, content_hits = { [s2] = 5 } })
eq(browse[1].score, 0, "content hits do not score while browsing")
local sum = search.local_items("abe", { agents = { agents[2] }, content_hits = { [s2] = 2 } })
local text_score = search.score({ "abe" }, { { text = "Abe", weight = 3 } })
close(sum[1].score, text_score + 2, "text and content scores add")
local dedupe = search.local_items("postgres", { agents = { agents[2] }, closed = { { name = "Ghost", session = s2, cwd = "/w/ghost" } }, content_hits = { [s2] = 4 } })
eq(#dedupe, 1, "a live agent and its history entry show once")

-- count argv
local rg = search.count_argv("/opt/homebrew/bin/rg", "postgres", "/root")
eq(#rg, 13)
eq(rg[1], "/opt/homebrew/bin/rg")
eq(rg[2], "-c")
eq(rg[8], "-g")
eq(rg[9], "*.jsonl")
eq(rg[10], "-e")
eq(rg[11], "postgres")
eq(rg[12], "--")
eq(rg[13], "/root")
local grep = search.count_argv("grep", "postgres", "/root")
eq(grep[2], "-rciF")
eq(grep[3], "--include=*.jsonl")
eq(grep[5], "postgres")
eq(grep[6], "--")
eq(grep[7], "/root")

-- parse_counts: last colon splits, zero/deep/hidden/non-jsonl are dropped
local root = "/Users/x/.omp/agent/sessions"
local one = root .. "/--proj:one--/2026-11-06T16-16-58-115Z_01a1.jsonl"
local ccc = root .. "/--proj--/2026-11-06T16-16-58-115Z_ccc.jsonl"
local stdout = table.concat({
	one .. ":3",
	root .. "/--proj--/2026-11-06T16-16-58-115Z_zero.jsonl:0",
	root .. "/--proj--/sub/deeper/c.jsonl:9",
	root .. "/--proj--/.hidden/d.jsonl:4",
	root .. "/--proj--/notes.txt:5",
	ccc .. ":12",
}, "\n") .. "\n"
local counts = search.parse_counts(stdout, root)
eq(counts[one], 3, "colons inside a path survive the split")
eq(counts[ccc], 12)
eq(counts[root .. "/--proj--/2026-11-06T16-16-58-115Z_zero.jsonl"], nil)
eq(counts[root .. "/--proj--/sub/deeper/c.jsonl"], nil, "too deep")
eq(counts[root .. "/--proj--/.hidden/d.jsonl"], nil, "hidden")
eq(counts[root .. "/--proj--/notes.txt"], nil, "not jsonl")
local n = 0
for _ in counts do n += 1 end
eq(n, 2)
local relative = search.parse_counts("./proj/f.jsonl:2\n./proj/g.jsonl:0\n", ".")
eq(relative["./proj/f.jsonl"], 2)
local trailing = search.parse_counts(root .. "/--p--/x.jsonl:1", root .. "/")
eq(trailing[root .. "/--p--/x.jsonl"], 1, "trailing slash in root")
-- Windows result paths: backslashes split like slashes under a Windows root, and counts are keyed
-- by the "/" spelling the session index uses.
local win_root = [[C:\Users\x\.omp\agent\sessions]]
local win_file = [[C:\Users\x\.omp\agent\sessions\--proj--\2026-11-06T16-16-58-115Z_w1.jsonl]]
local win_deep = [[C:\Users\x\.omp\agent\sessions\--proj--\sub\deep\g.jsonl]]
local win_counts = search.parse_counts(win_file .. ":2\n" .. win_deep .. ":9\n", win_root)
eq(win_counts["C:/Users/x/.omp/agent/sessions/--proj--/2026-11-06T16-16-58-115Z_w1.jsonl"], 2, "a backslash path under a Windows root counts as inside")
eq(win_counts["C:/Users/x/.omp/agent/sessions/--proj--/sub/deep/g.jsonl"], nil, "Windows segments split like POSIX ones")

-- path_info
local id = "01a1b1a6-2503-77d2-a8f9-8984a6635e4d"
local info = search.path_info(root .. "/--proj--/2026-11-06T16-16-58-115Z_" .. id .. ".jsonl")
eq(info.id, id)
eq(info.started, "2026-11-06T16:16:58.115Z")
local missing = search.path_info("notes.jsonl")
eq(missing.id, nil)
eq(missing.started, nil)

-- session_header: first two complete lines, tolerant of junk and truncation
local title_line = '{"type":"title","title":"Migrate PG","updatedAt":"2026-11-06T17:38:42.753Z"}'
local session_line = '{"cwd":"/Users/x/proj","id":"' .. id .. '","timestamp":"2026-11-06T16:16:58.115Z","type":"session"}'
local decoded = {
	[title_line] = { type = "title", title = "Migrate PG", updatedAt = "2026-11-06T17:38:42.753Z" },
	[session_line] = { cwd = "/Users/x/proj", id = id, timestamp = "2026-11-06T16:16:58.115Z", type = "session" },
}
local function decode(line)
	local value = decoded[line]
	if not value then error("bad json") end
	return value
end
local header = search.session_header(title_line .. "\n" .. session_line .. "\n", decode)
eq(header.title, "Migrate PG")
eq(header.cwd, "/Users/x/proj")
eq(header.id, id)
eq(header.updated, "2026-11-06T17:38:42.753Z")
local no_title = search.session_header(session_line .. "\n", decode)
eq(no_title.title, nil)
eq(no_title.cwd, "/Users/x/proj")
eq(no_title.id, id)
local truncated = search.session_header(title_line .. "\n" .. string.sub(session_line, 1, 20), decode)
eq(truncated.title, "Migrate PG")
eq(truncated.cwd, nil, "a clipped second line is not decoded")
local junk = search.session_header("not json\n" .. session_line .. "\n", decode)
eq(junk.cwd, "/Users/x/proj", "an invalid first line does not stop the second")
local empty = search.session_header(title_line, decode)
eq(empty.title, nil, "a file with no complete line yields nothing")

-- disk rows
local p1 = root .. "/--proj--/2026-11-06T16-16-58-115Z_" .. id .. ".jsonl"
local p2 = root .. "/--other--/2026-11-07T10-00-00-000Z_01b2b2b2-2503-77d2-a8f9-8984a6635e4d.jsonl"
local p3 = root .. "/--gone--/2026-11-08T09-00-00-000Z_01c3c3c3-2503-77d2-a8f9-8984a6635e4d.jsonl"
local per_term = { { [p1] = 5, [p2] = 2, [p3] = 10 }, { [p1] = 1, [p2] = 9 } }
local headers = {
	[p1] = { title = "Auth fix", cwd = "/Users/x/proj", id = "id1", updated = "2026-11-06T17:38:42.753Z" },
	[p2] = { cwd = "/Users/x/other", updated = "2026-11-07T11:00:00.000Z" },
}
local disk = search.disk_items(per_term, headers, {}, nil)
eq(#disk, 2, "AND across term maps drops p3")
eq(disk[1].path, p2, "higher summed count wins")
eq(disk[1].label, "other", "label falls back to the cwd basename")
assert(string.find(disk[1].detail, "other", 1, true) ~= nil)
eq(disk[1].session, "01b2b2b2-2503-77d2-a8f9-8984a6635e4d", "session falls back to the path id")
eq(disk[2].label, "Auth fix")
eq(disk[2].session, "id1", "header id beats the path id")
assert(disk[1].score > disk[2].score)
local excluded = search.disk_items(per_term, headers, { ["01b2b2b2-2503-77d2-a8f9-8984a6635e4d"] = true }, nil)
eq(#excluded, 1)
eq(excluded[1].path, p1)
local limited = search.disk_items(per_term, headers, {}, 1)
eq(#limited, 1)
eq(limited[1].path, p2)
local tie = search.disk_items({ { [p1] = 1, [p2] = 1 } }, headers, {}, nil)
eq(tie[1].path, p2, "equal score: newest first")
eq(#search.disk_items({ { [p1] = 1 }, { [p3] = 1 } }, headers, {}, nil), 0, "no shared path")

eq(table.concat(search.disk_candidates(per_term, 1), "\n"), p2)
eq(table.concat(search.disk_candidates(per_term, nil), "\n"), p2 .. "\n" .. p1)
eq(next(search.disk_candidates({ { [p1] = 1 }, { [p3] = 1 } }, nil)), nil)

local hits = search.disk_hits(per_term)
close(hits[id], math.log(6) + math.log(2))
close(hits["01b2b2b2-2503-77d2-a8f9-8984a6635e4d"], math.log(3) + math.log(10))
local dup_a = root .. "/--a--/2026-11-06T16-16-58-115Z_" .. id .. ".jsonl"
local dup_b = root .. "/--b--/2026-11-06T16-16-58-115Z_" .. id .. ".jsonl"
local dup_hits = search.disk_hits({ { [dup_a] = 1, [dup_b] = 100 } })
local dup_count = 0
for _ in dup_hits do dup_count += 1 end
eq(dup_count, 1, "one id though several paths")
close(dup_hits[id], math.log(101), "max score wins for a repeated id")

-- pick rows
local picked = search.pick_items(items, disk)
eq(#picked, 8)
eq(picked[1].group, "Open sessions")
eq(picked[1].icon, "loader")
eq(picked[3].group, "Idle sessions")
eq(picked[3].icon, "clock")
eq(picked[6].group, "Workspaces")
eq(picked[6].icon, "folder")
eq(picked[7].group, "All sessions")
eq(picked[7].icon, "search")
eq(picked[2].pane, 2, "item keys ride along")
eq(picked[7].path, disk[1].path)
eq(picked[1].score, 0)

print("search checks passed")
return true
