local h = require("./spec/harness")
local agents = require("./terminal_agents")

local TRUST = "Do you want to trust the files in this folder?\n❯ No, exit\n  Yes, I trust this folder\n  Enter to confirm · Esc to cancel"
local IDLE = "> \n? for shortcuts"
local SPINNER = "\226\160\139" -- U+280B, a braille spinner frame

h.suite("terminal agents", function(s)
	s.test("scan output maps known harness panes and drops unknown keys", function()
		s.eq(agents.parse_scan("12345 claude\n23456 pi\n34567 vim\n\n"), { [12345] = "claude", [23456] = "pi" })
		s.eq(agents.parse_scan(""), {})
	end)

	s.test("Antigravity agy and antigravity processes are detected with brand icon and label", function()
		s.eq(agents.parse_scan("12345 agy\n23456 antigravity\n"), { [12345] = "agy", [23456] = "antigravity" })
		s.eq(agents.label("agy"), "Antigravity")
		s.eq(agents.label("antigravity"), "Antigravity")
		s.eq(agents.ICONS.agy, "provider-google-antigravity")
		s.eq(agents.clean_title("agy", "agy", "/tmp/proj"), "Antigravity")
		s.eq(agents.classify_title("zsh", "agy --continue"), "agy")
		s.eq(agents.classify_title("agy", nil), "agy")
		s.eq(agents.classify_screen("Antigravity CLI 1.6.6\n> \n? for shortcuts"), "agy")
		s.ok(agents.SCAN:find("agy", 1, true) ~= nil)
	end)

	s.test("ACP chat commands map to their harness key without touching OMP", function()
		s.eq(agents.acp_key({command = "tern acp agy --resume abc"}, {program = "tern"}), "agy")
		s.eq(agents.acp_key({command = "/Applications/Tern.app/Contents/MacOS/tern acp --typed=agy"}, {program = "zsh"}), "agy")
		s.eq(agents.acp_key({command = "tern acp claude"}, {program = "zsh"}), "claude")
		s.eq(agents.acp_key({command = "tern acp codex"}, {program = "zsh"}), "codex")
		s.eq(agents.acp_key({command = "/Users/aftin/.local/bin/agy"}, {program = "agy"}), nil)
		s.eq(agents.acp_key({command = nil}, {program = "omp"}), nil)
	end)

	s.test("surface_messages extracts ACP tool calls and skips nested tool output", function()
		local tree = {main = {k = "col", c = {
			{k = "card", p = {role = "omp.user"}, c = {
				{k = "row", p = {role = "omp.user.tools"}},
				{k = "md", p = {text = "Run ls please"}},
			}},
			{k = "card", p = {role = "omp.assistant"}, c = {
				{k = "tool", p = {name = "bash", intent = "List files", command = "ls -la", status = "done"}, c = {
					{k = "ansi", p = {role = "omp.tool.bash.output", text = "a.txt\nb.txt"}},
				}},
				{k = "tool", p = {name = "read_file", target = "/tmp/a.txt", title = "Read", status = "running"}},
			}},
			{k = "checklist", p = {phases = {{items = {
				{id = "1", text = "one", status = "done"},
				{id = "2", text = "two", status = "pending"},
			}}}}},
		}}}
		local msgs, todo = agents.surface_messages(tree)
		s.eq(todo, {done = 1, total = 2})
		s.eq(#msgs, 2)
		s.eq(msgs[1].role, "user")
		s.eq(msgs[1].text, "Run ls please")
		s.eq(msgs[2].role, "assistant")
		s.eq(#msgs[2].tools, 2)
		s.eq(msgs[2].tools[1].name, "bash")
		s.eq(msgs[2].tools[1].target, "ls -la")
		s.eq(msgs[2].tools[1].intent, "List files")
		s.eq(msgs[2].tools[1].status, "done")
		s.eq(msgs[2].tools[2].name, "read")
		s.eq(msgs[2].tools[2].status, "running")
	end)

	s.test("a running command's basename identifies the harness", function()
		s.eq(agents.classify_title("zsh", "/usr/local/bin/codex --resume"), "codex")
		s.eq(agents.classify_title("zsh", [[C:\tools\codex\codex --resume]]), "codex")
	end)

	s.test("each remote title form identifies its harness", function()
		s.eq(agents.classify_title("OpenCode v1.2", nil), "opencode")
		s.eq(agents.classify_title("OC | build", nil), "opencode")
		s.eq(agents.classify_title("π - ~/proj", nil), "pi")
		s.eq(agents.classify_title("✳ Claude Code", nil), "claude")
		s.eq(agents.classify_title(SPINNER .. " Claude working", nil), "claude")
	end)

	s.test("titles without a harness signature are not classified", function()
		s.eq(agents.classify_title("vim notes.md", nil), nil)
		s.eq(agents.classify_title("Claude Code", nil), nil)
	end)

	s.test("clean_title falls back to the label for titles that name no session", function()
		s.eq(agents.clean_title("", "claude", "/tmp/x"), "Claude Code")
		s.eq(agents.clean_title("zsh", "claude", "/tmp/x"), "Claude Code")
		s.eq(agents.clean_title("x", "claude", "/home/me/x/"), "Claude Code")
		s.eq(agents.clean_title("me@laptop:~/x", "claude", "/tmp/x"), "Claude Code")
		s.eq(agents.clean_title("claude", "claude", "/tmp/x"), "Claude Code")
	end)

	s.test("clean_title strips harness glyphs and keeps the real title", function()
		s.eq(agents.clean_title("✳ Fix parser", "claude", "/tmp/x"), "Fix parser")
		s.eq(agents.clean_title(SPINNER .. " Refactor", "claude", "/tmp/x"), "Refactor")
		s.eq(agents.clean_title("π - notes", "pi", "/tmp/x"), "notes")
		s.eq(agents.clean_title("OC | build", "opencode", "/tmp/x"), "build")
	end)

	s.test("trust and y/n prompts need input; an idle prompt does not", function()
		s.ok(agents.needs_input(TRUST))
		s.ok(agents.needs_input("Continue? (y/n)"))
		s.eq(agents.needs_input(IDLE), false)
	end)

	s.test("first sight of a static screen is idle", function()
		s.eq(agents.state(nil, IDLE, 0).state, "idle")
	end)

	s.test("a changed screen is working for 2500 ms, then idle while unchanged", function()
		local first = agents.state(nil, IDLE, 0)
		local changed = agents.state(first, "> build\n? for shortcuts", 1000)
		s.eq(changed.state, "working")
		s.eq(agents.state(changed, "> build\n? for shortcuts", 3499).state, "working")
		s.eq(agents.state(changed, "> build\n? for shortcuts", 3500).state, "idle")
	end)

	s.test("an unchanged screen keeps the timestamp of its last change", function()
		local first = agents.state(nil, IDLE, 0)
		local changed = agents.state(first, "> build", 1000)
		local same = agents.state(changed, "> build", 3600)
		s.eq(same.changed_at, 1000)
	end)

	s.test("a prompt on screen overrides working", function()
		local first = agents.state(nil, IDLE, 0)
		s.eq(agents.state(first, TRUST, 1000).state, "waiting_input")
	end)

	s.test("harness banner text identifies each screen", function()
		s.eq(agents.classify_screen("Welcome to Claude Code!\n> "), "claude")
		s.eq(agents.classify_screen("Claude Code v1.2.3"), "claude")
		s.eq(agents.classify_screen("OpenAI Codex\n> "), "codex")
		s.eq(agents.classify_screen("Type your message or @path/to/file"), "gemini")
		s.eq(agents.classify_screen("Aider v0.72.1"), "aider")
	end)

	s.test("plain shell output, empty and non-string screens are not classified", function()
		s.eq(agents.classify_screen("$ ls\nREADME.md  spec"), nil)
		s.eq(agents.classify_screen(""), nil)
		s.eq(agents.classify_screen(nil), nil)
		s.eq(agents.classify_screen(42), nil)
	end)

	s.test("a shell merely naming claude is not a harness screen", function()
		s.eq(agents.classify_screen("$ which claude\n/opt/homebrew/bin/claude"), nil)
	end)

	s.test("model.build carries ACP harness_key onto non-synthetic agent cards", function()
		local model = require("./model")
		local build = model.build(
			{{id=1, name="proj", current=true}},
			{{id=10, session=1, pane=5}},
			{{pane=5, tab=10, kind="agent", title="Fix bug", cwd="/p"}},
			{{pane=5, state="idle", title="Fix bug", cwd="/p", model="Orchestrator (Neon)", harness_key="agy"}},
			{}, {}, {}, {}, {}
		)
		s.eq(build.agents[1].harness, "agy")
	end)
end)

return true
