# Several hosts and phones: design

## What Tern gives a plugin

- The **window half** (`window.luau`) runs in each desktop window and acts on every pane in it, remote panes included. It can read hosts (`cx.hosts:list()`: state, RTT, detail, panes, sessions), read screens (`cx.session:read`), and run local processes only (`tern.process.run`, `tern.fs`).
- The **host half** (`sidebar-host.luau`, the sidebar block) runs in the daemon of the machine that owns the pane. A phone is a client: it runs no host halves and shows blocks the daemon holds.
- `tern inspect --json` lists the panes of this computer's daemon only. A VPS pane never appears there.

So: anything that needs a command or a file on the VPS (git worktrees, session files, `omp usage`, process scan) is out of reach of the window half. Everything below uses only what a window can already see.

## Modules

| Module | Role |
| --- | --- |
| `hosts.luau` (pure, specced) | `reach` (ok / wait / verify / down), `reason`, `rtt`, `others` (activity tally per other host), `summary` |
| `view.luau` | host chip with the host's name, `cp-hosts-others` rows (click `host-pick:<id>`), workspace groups with `cp-host-divider`, unreachable agent cards |
| `window.luau` | `host-pick` action, host picker and `use_host` toasts that say why, remote harness screen probe, canvas titles |
| `terminal_agents.luau` | `classify_screen`: banner-based harness detection for remote terminals |
| `switchboard.css` | host rows, unreachable cards, `html.tn-phone` finger-sized rules |

## Decisions

1. **Unified by default.** Workspaces from every host sit in one list, the current host first, each other host under a heading with its RTT or its problem. A setting returns to the old per-host list. Reason: switching host is a global side effect, and on a phone it is also a side effect on the computer's window.
2. **Other hosts stay visible.** A host with agents or a problem gets one row (`1 needs input · 2 running`). A VPS agent waiting on you no longer hides behind the chip.
3. **Never show a stale state.** A card on a host that is not `connected` says "Unreachable" and the reason; counts for that host stop.
4. **Probe the screen, not the machine.** Remote harness detection adds one 25-line screen read per call, one pane at a time, each pane at most every 30 s, only for reachable hosts with no title evidence. The banners are specific phrases; a miss changes nothing.
5. **Phone.** Plugin styles reach the phone through the host catalog, so `html.tn-phone .switchboard` rules apply there: 44 px rows, 36 px icon buttons. Blocks are titled after their workspace so Tern's phone Panes list no longer shows a column of "Switchboard".

## Not done, and what unblocks it

| Item | Why | Needs |
| --- | --- | --- |
| Remote checkout/worktree badge | needs `git`/`ovnfs` on the VPS | a command API for a window, or a probe in the VPS's own host half sending results to the window |
| Remote OMP session identity (pins, Closed, resume, auto-close) | session ids come from `tern inspect` on this computer | same |
| Quota rings per host | `omp usage` runs locally | same |
| Phone without the computer's window open | the window half fills the sidebar; the phone runs none (iOS documented, Android not) | a host-half renderer, or the plugin installed on the phone |

The probe route exists: a block can `cx:open("switchboard://sidebar/<route>/<json>")` to a window. A VPS-side block would need a sidebar open there to run, so it wants testing against a real VPS before it is built.
