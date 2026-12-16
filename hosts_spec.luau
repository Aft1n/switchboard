local h = require("./spec/harness")
local hosts = require("./hosts")

h.suite("hosts", function(s)
	s.test("each host state maps to its reach", function()
		s.eq(hosts.reach({ state = "connected" }), "ok")
		s.eq(hosts.reach({ state = "connecting" }), "wait")
		s.eq(hosts.reach({ state = "reconnecting" }), "wait")
		s.eq(hosts.reach({ state = "stalled" }), "wait")
		s.eq(hosts.reach({ state = "verify" }), "verify")
		s.eq(hosts.reach({ state = "failed" }), "down")
		s.eq(hosts.reach(nil), "ok")
	end)

	s.test("a failed host carries the connection error when there is one", function()
		s.eq(
			hosts.reason({ state = "failed", detail = { error = "ssh: connect to host vps port 22: Connection refused" } }),
			"Connection failed · ssh: connect to host vps port 22: Connection refused"
		)
		s.eq(hosts.reason({ state = "failed", detail = { error = "" } }), "Connection failed")
	end)

	s.test("a host awaiting trust shows its fingerprint", function()
		s.eq(
			hosts.reason({ state = "verify", detail = { fingerprint = "SHA256:abc123" } }),
			"Verify the host key SHA256:abc123 in Tern’s host controls"
		)
		s.eq(hosts.reason({ state = "verify", detail = {} }), "Verify the host key in Tern’s host controls")
	end)

	s.test("a reconnect reports the attempt number when known", function()
		s.eq(hosts.reason({ state = "reconnecting", detail = { attempt = 3 } }), "Reconnecting · attempt 3")
		s.eq(hosts.reason({ state = "reconnecting", detail = {} }), "Reconnecting…")
	end)

	s.test("rtt rounds to whole milliseconds for a reachable remote host", function()
		s.eq(hosts.rtt({ kind = "remote", state = "connected", rtt_ms = 12.4 }), "12 ms")
		s.eq(hosts.rtt({ kind = "remote", state = "connected", rtt_ms = 12.5 }), "13 ms")
	end)

	s.test("rtt is nil for a local host, an unreachable host and a missing measurement", function()
		s.eq(hosts.rtt({ kind = "local", state = "connected", rtt_ms = 5 }), nil)
		s.eq(hosts.rtt({ kind = "remote", state = "failed", rtt_ms = 5 }), nil)
		s.eq(hosts.rtt({ kind = "remote", state = "connected" }), nil)
		s.eq(hosts.rtt(nil), nil)
	end)

	s.test("others excludes the current host and counts only reachable hosts' agents", function()
		local current = { id = 1, name = "laptop", kind = "local", state = "connected" }
		local vps = { id = 2, name = "vps", kind = "remote", state = "connected" }
		local lost = { id = 3, name = "lost", kind = "remote", state = "failed" }
		local entries = hosts.others({
			current,
			vps,
			lost,
		}, {
			{ host = current, state = "working" },
			{ host = vps, state = "working" },
			{ host = vps, state = "waiting_input" },
			{ host = vps, state = "idle" },
			{ host = lost, state = "working" },
		}, 1)
		s.eq(entries, {
			{ host = vps, reach = "ok", working = 1, waiting = 1, total = 3 },
			{ host = lost, reach = "down", working = 0, waiting = 0, total = 1 },
		})
	end)

	s.test("an unreachable host is listed without agents; an idle reachable host is not", function()
		local down = { id = 2, name = "down", kind = "remote", state = "failed" }
		local idle = { id = 3, name = "idle", kind = "local", state = "connected" }
		local entries = hosts.others({ down, idle }, {}, 1)
		s.eq(entries, { { host = down, reach = "down", working = 0, waiting = 0, total = 0 } })
	end)

	s.test("others lists busy hosts before quiet ones, then by name", function()
		local alpha = { id = 2, name = "alpha", state = "connected" }
		local beta = { id = 3, name = "beta", state = "connected" }
		local zulu = { id = 4, name = "zulu", state = "connected" }
		local down = { id = 5, name = "down", state = "failed" }
		local entries = hosts.others({
			alpha,
			zulu,
			beta,
			down,
		}, {
			{ host = alpha, state = "idle" },
			{ host = zulu, state = "working" },
			{ host = beta, state = "waiting_input" },
		}, 1)
		local names = {}
		for _, entry in entries do
			table.insert(names, entry.host.name)
		end
		s.eq(names, { "beta", "zulu", "alpha", "down" })
	end)

	s.test("summary reports waiting and working counts", function()
		s.eq(hosts.summary({ reach = "ok", working = 1, waiting = 2, total = 3 }), "2 needs input · 1 running")
		s.eq(hosts.summary({ reach = "ok", working = 0, waiting = 1, total = 1 }), "1 needs input")
	end)

	s.test("summary counts idle agents in singular and plural", function()
		s.eq(hosts.summary({ reach = "ok", working = 0, waiting = 0, total = 1 }), "1 agent idle")
		s.eq(hosts.summary({ reach = "ok", working = 0, waiting = 0, total = 2 }), "2 agents idle")
	end)

	s.test("summary of an unreachable host is its reason", function()
		s.eq(
			hosts.summary({ host = { state = "failed", detail = { error = "timed out" } }, reach = "down" }),
			"Connection failed · timed out"
		)
	end)
end)

return true
