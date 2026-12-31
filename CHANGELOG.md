# Changelog

## 0.2.6

- Added a `+` button on every Workspaces project row to open a new terminal tab directly inside that project (works for projects with 0 tabs and switches to a non-local project's host first, just like selecting a tab there).

## 0.2.5

- Projects in Workspaces no longer disappear when their last tab closes: Switchboard disables Tern's `close_empty_sessions` preference while active, so workspaces stay (with 0 tabs) until closed manually from Switchboard. Auto-close still closes only idle agent tabs.
- Antigravity (`agy` / `antigravity`) in terminal panes is now detected and listed in Agents with its brand icon, label, and screen-banner fallback for remote hosts.
- Tern ACP chats (Antigravity, OpenCode, Claude Code, Codex, Copilot, Vibe) now show their harness brand icon and label in Agents and read tool steps and todo progress from the live ACP chat surface, including chats launched by typing `agy` inside a shell.

## 0.2.4

- Fix (macOS, Linux): folder comparison follows the OS. Linux keeps case, so `/work/Repo` and `/work/repo` are two projects instead of one (adoption and tree restore no longer mix them up); macOS ignores case everywhere, including the project label and worktree badge checks that were case-sensitive. On macOS `/private/tmp`, `/private/var` and `/private/etc` read as `/tmp`, `/var` and `/etc`, so a workspace saved as `/tmp/x` matches a pane reporting `/private/tmp/x`.
- Fix: a workspace named like its folder (`Structor`) owns that folder's subfolders again on Linux, where the check compared a lower-cased path with the name.

## 0.2.3

- Fix: Windows folders read like POSIX ones. A workspace opened from `C:\Users\me\project` is named `project` instead of the whole path, "add project folder" accepts drive, UNC and backslash paths, and the workspace that owns a folder, tab titles, agent project labels and checkout/worktree badges no longer depend on `/` being the separator.
- Fix (Windows): the home folder falls back to `USERPROFILE` when `HOME` is unset, so new tabs start in your home, the sessions-root fallback and the home guard in tab adoption work, and `omp`/`rg` are found under it. Containment checks on Windows folders ignore case, and extended-length (`\\?\C:\...`, `\\?\UNC\...`) paths read like plain ones.

## 0.2.2

- New: Settings → High contrast (outdoor). Keeps the dark design and theme hues, tuned for direct sunlight: solid backdrop instead of glass, brighter text and status colors, stronger tints with real borders, a bold accent frame on the selected tab and agent card, no opacity dimming, bolder provider rings. Off by default.

## 0.2.1

- Fix: agent cards, hovers and the pinned-agents board were see-through on Tern 0.9.58, which no longer defines `--ink` or the popover surface tokens. Switchboard now defines them, so cards keep their tint and popovers are solid.
- Fix: the pinned selected workspace tab has a solid accent-tinted background with an outline and shadow, so it reads as floating above the rows it overlaps.
- Fix: tab rows keep 6px on the right, and two-line tabs (title plus address) grow to fit instead of cutting into the card edges.
- Layout miniatures appear only for tabs with a split or floating panes. Floating panes show one chip with a count instead of a clipped rectangle.
- Fix: pane corners in the islands and tiles layouts use Tern's `--tn-card-r` (the old tokens did not exist).
- Fix: the plugin no longer trips Tern's 50 ms timer budget (which paused it for 5 s). Prewarm, agent info, transcript sampling and the subagent read each run in their own tick.

## 0.2.0

- ⌘B (or ⌥⇧B) hides and shows the sidebar. While Switchboard is on it switches the window to side tabs, because Tern disables View › Hide Sidebar (and lets it swallow ⌘B) with horizontal tabs; Switchboard already hides both tab strips. Restoring Tern's sidebar switches back.
- Tabs opened outside Switchboard (`tern DIR`, a shell) that land in Default move into the workspace of their project folder. Folders outside any project, or in a broad workspace such as Developer or home, stay in Default.
- Sidebar width presets now start at 12% (12, 14, 16 … 40%).
- Sidebar panes are titled with their workspace name (mobile Panes and default tab labels) instead of the block title "Switchboard".
- Search: two icons. The magnifier in Workspaces picks a workspace. The one in Agents opens a live-filtered picker of every agent tab and OMP session (open, idle, then all on disk, newest first) searchable by title, project folder and id as you type. "Search inside session transcripts…" adds full-text search (ripgrep, grep fallback) over every session, ranked by hits, with titles and folders counted too.
- New setting: Show Switchboard header. Off hides the logo row (a ready Tern update keeps a bare row for its icon), freeing a row for agents.
- Auto-close: agent tabs idle for 3 days (default) are closed automatically, without moving focus. Change it in Settings → Auto-close idle agent tabs: Off, 12 hours, 1 day, 3 days or 1 week. Only a tab holding a single idle local OMP agent closes; pinned, focused, working, waiting, remote and multi-pane tabs are kept. Closed agents stay in Closed and in Search.
- Hosts: the chip names the VPS, with its round-trip time in the tooltip, and a row under Workspaces shows what the other hosts' agents are doing (click to switch). New setting "Workspaces from all hosts" (on) lists every host's workspaces under its name.
- Hosts: agents on a connecting, stalled, reconnecting, unverified or failed host show "Unreachable" with the reason instead of a stale state; host toasts and the host picker name the reason.
- Remote terminals: harnesses are also recognised from the banner on screen (Claude Code, Codex, Gemini CLI, Aider). The quota rings are labelled as this computer's accounts.
- Phone: finger-sized rows and buttons; the sidebar title and VPS canvas titles follow the workspace name.
- Workspaces list at most one empty tab (the focused one, else the first).
- Fix: the sidebar no longer resizes by itself. A moved divider is read only while its tab is on screen (a hidden tab is measured in other cell sizes, which looked like a drag and was pushed to every tab) and only once two samples agree; one-cell jitter no longer re-resizes tabs on every visit. The minimum width is 12%.

## 0.1.16

- Fix: shared-session sidebars no longer flip between windows. One window owns each canvas sidebar through a short lease (a local window always outranks a remote one, same-rank windows settle deterministically, and a lost owner is replaced after 15 s). The owner skips unchanged pushes and only heartbeats the lease.
- Fix: windows keep one canvas per tab (the lowest pane id) and close only duplicates. Remote-perspective windows no longer close or overwrite block sidebars that their host runs.
- Plugin reload still closes this host's stale block sidebars once, but adopts existing canvases instead of recreating them.
- Fix: window dragging on Windows with Tern's own window controls (drag band above the panes and the sidebar header).

## 0.1.14

- Compact sidebar layout: smaller brand and host controls, tighter workspace and tab rows, reduced footer padding, and a 5px default content padding.
- Fullscreen-aware top padding on macOS: 4px in fullscreen and 24px when windowed, rechecked while running.
- New settings: place the sidebar on the right, custom content padding from 0 to 12px, show or hide card status, project, model, isolation and todo, tab subtitles, the subagent dropdown, and the plugin shortcuts row.
- Removed the branch dot from tab rows.
- Agent cards rank waiting-input first, then working, then finished; live activity updates recency while the focused row stays put.
- New Vertical spacing setting (Tight, Snug, Comfortable, Roomy) scales workspace rows, tab rows, cards and section gaps together; Comfortable is the default.
- Agents header is one row: a running and total chip with a live dot and soft glow, no separate summary line. The bell turns amber and glows when something needs you.
- Section headings are small uppercase labels; the host selector chevron points down; agent cards waiting on you get a faint amber wash and outline; hover close and pin buttons are quieter; keyboard focus rings on every control.
- Model name and the current-step line on agent cards are dimmer so the title and state lead.

## 0.1.13

- Quota refresh runs the same omp as agent launches (`OMP_BIN`, `~/.local/bin`, `~/.bun/bin`, Homebrew, PATH) instead of only Tern's managed binary. Quotas now work with an omp Tern does not manage, and stop showing "Limits unavailable" when the managed path moved.

## 0.1.12

- Running agents no longer render as idle when their OMP transcript is empty. An empty transcript is not treated as idle evidence anymore, so a terminal-run OMP session keeps Tern's working state instead of showing "Activity not reported".
- Mid-run steers no longer blank the live step line. The latest tool call stays visible while the agent works, and a working agent with no step history shows a pulsing "Working…" instead of "No tool steps yet".

## 0.1.11

- `alt+shift+n` no longer fails with "attempt to call a nil value": the new-chat-tab command forward-declares the workspace lookup it calls before the definition line is reached.
- Project colors now come from Tern's own ANSI tokens again: six hue families contribute pure and neighbouring mixes in 36 slots, two muted tones keep the sidebar quiet, red stays reserved, and consecutive projects never share a hue family. The workspace folder cover carries the same color class as the workspace name, agent cards and agent tabs, so one project reads as one color everywhere.

## 0.1.10

- "Restore saved tree" only appears for unexpected project loss now: closing a workspace from Switchboard is intentional and forgets that saved project, so one deliberate close no longer looks like a crash. Hover the banner for a preview of the projects and agent tabs it would rebuild, or discard the saved projects with the trash button.

## 0.1.9

- Pinned agents moved behind a pin button in the Agents header with a count badge. It opens a board of detailed pinned cards — agent name, project, state, latest step and todo; model and folder stay in the hover tooltip. Cards fill the sidebar width and wrap into columns only when names fit; each card's top-right pin-with-slash unpins without closing the tab. Live cards focus their pane, and closed cards with an omp session reopen. Closed agents can now be pinned from their Closed cards. The old strip above the list is gone; pins survive tab closes and reloads, and the broom leaves them alone.

## 0.1.8

- Switchboard keeps a durable tree history in kv: every project, each tab's split layout, and every pane's omp session id. When a daemon reset or update drops projects, a "Restore saved tree" banner and the palette command `Switchboard: restore saved tree` recreate the projects, rebuild tabs that contain agents with their splits and resume those agents (bounded to 15 tabs and 12 agents, the rest stay resumable Closed cards); shell-only layouts are skipped.
- Each workspace shows a parked-pane badge when Tern has parked panes whose folder belongs there. Hovering (or clicking) the badge opens a card of rich rows in Tern's own terms: kind icon, block title and kind · folder; choosing one switches to that workspace and unparks the pane.
- The footer launcher row keeps your custom plugin shortcuts, scrolls sideways like the quota row, and separates two fixed slots: a grid button that opens a hover card, and the add button. The card lays built-in Tern blocks (task manager, board, git, browser, screen, agent, shell, notebook, note, database, canvas, Carly) out as three vertical category columns of square icon tiles instead of one long list. Built-in blocks open as centered overlay windows with a dimmed backdrop: Git uses Tern's own glimpse, and the rest (task manager, board, screen, shell, agent, browser, notebook, …) are opened, floated, and restyled into a centered card by a plugin style sheet. The float header stays on top: "Expand picture in picture" (⇧⌘↵) fills the block area, "Return to split" makes the card a tiled block, and "Close block" ends it; the style is dropped as soon as it leaves the float.
- Agent todo bars no longer vanish when the todo tool call scrolls out of the short transcript window: a missing list gets a deeper read now and then and is carried forward until a new turn starts.
- The Agents header bell shows Tern's native inbox count (the panes with an unseen alert) as a badge; a click still opens the inbox.
- When Tern has a downloaded build waiting for a restart, an update icon appears in the header; a click runs Tern's own Restart to Update. The icon follows Tern's `ready` field in its update state, not leftover download folders.

## 0.1.7

- Renders no longer trip Tern's 50 ms budget: `tern.ui.el` copies its whole child subtree on every call, so the nested containers over all cards cost 30-185 ms of Lua per render. Containers now take their children by reference. This was why a resumed or new session sometimes appeared only after switching tabs.
- A session no longer shows twice (live and closed): a record made before the session id was known merges into the session record with the same name and folder, and every duplicate session is merged on update.
- A new agent on a reused pane id and folder no longer takes over a closed session's history record.
- Tabs opened for a project or a resumed session no longer land in the previous workspace: the workspace switch applies a frame late, so the tab now opens on the next tick. Resume also opens in the workspace that owns the session's folder.

## 0.1.6

- Fix the "duplicate child key closed:…" popup: a session recorded twice in history now merges to its oldest entry, and the sidebar renders each closed session once.

## 0.1.5

- Agent cards have a close x on hover that closes the agent's tab, like the x on workspace tab rows. Right-click "Close block" on the sidebar still closes the sidebar itself: Tern's menu names no row.

## 0.1.4

- Fix sessions that vanish or open wrong after a Tern budget pause: while the timer hook is paused (up to 5 min), clicks and new tabs repaint the sidebar from the click or event itself instead of waiting on a timer, and a pending focus retry no longer fires minutes late.
- A resync no longer serves the tree built for a background tab's prewarm.
- Sidebar cards carry their slot key, so incremental patches match (every card change used to fall back to a full resync). A patch only goes to a pane that saw the previous render; quota changes send the full tree.
- A repaint with nothing changed builds no `tern.ui` nodes and reuses the encoded tree. Each `tern.ui` call took 1-100 ms live, so the 2 s heartbeat render ran 40-400 ms and tripped Tern's 50 ms timer budget.
- Steps over 40 ms are logged as `switchboard: slow <step>` in tern.log.

## 0.1.3

- Sidebar updates are incremental: a block gets only the cards that changed (a few KB) with a full-tree resync fallback, and only the visible tab's sidebar is kept in sync.
- Repaints are cheaper: styles apply only when they change, background sidebars are not re-pushed, same-tab clicks do no window work, and card projects name the folder the agent runs in.
- Clicking an agent card always selects it: the block flips the highlight locally, the window confirms the authoritative pane, and a focus that lands a frame late is retried.
- Each card is memoized by its own inputs, so a poll or click rebuilds only the cards that changed.
- Fewer timers and child processes: one timer chain removed, subagent reads at 3 s per agent, process scan at 10 s, isolation scan at 5 min.

## 0.1.2

- OMP vibe workers from `vibe_spawn`/`vibe_wait` results appear in the agent card's subagent list, read from the session file at most every 4 s; clicking one opens its thread.
- `/new` in OMP replaces the session in the same pane again: no tab moves, no resume. The previous session goes to Closed and the pane's card resets.
- Title, cwd and focus events only mark the window dirty; the next poll refreshes it and an idle heartbeat refreshes it every 5 s, which stops Tern's 50 ms budget pauses that left cards on "Loading activity…".

## 0.1.1

- Fix agent cards stuck on "loading" (one re-reading pane starved the rest) and show an idle agent's last real steps when its newest turn used no tools.
- Keep window callbacks under Tern's 50 ms budget: render on its own tick, native JSON for `tern inspect`, sidebar updates go to the visible tab first.
- Subagent dropdown opens and closes correctly; notifications only while Tern is in the background.

## 0.1.0 (initial release)

- Workspace and agent sidebar for Tern: workspaces with tabs, agents with state labels, a pinned focused workspace tab, instant subagent disclosure, keyboard shortcuts.
- Live omp steps, todos and subagents in each agent card.
- Other coding harnesses in terminal panes (Claude Code, Codex, pi, OpenCode, Grok Build and similar), best-effort: local panes by a process scan, remote panes by their titles. States come from screen activity. Brand icons appear before titles.
- Provider quota rings from `omp usage`, with a status-bar segment that refreshes them.
- Host-aware routing: workspaces follow the host chip, agents are listed together, and actions switch to the owning host first.
- Notifications on macOS when Tern is not frontmost.
