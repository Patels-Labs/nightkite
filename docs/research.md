# Nightkite research: Orca and Herdr

Date: 7 December 2026. Sources: shallow clone of `stablyai/orca` (v1.4.214, 50 commits to 7 Dec 2026), a full clone of `herdrdev/herdr` (v0.9.5, 1,889 commits), and `herdrdev/herdr-app` (v0.1.20, last 200 commits). Paths below are relative to each repo. Nothing was built or run, so the performance notes come from the code, not measurements.

## Which "Herdr" this is

Herdr is three repositories:
- **`herdrdev/herdr`:** the original terminal UI (TUI).
- **`herdrdev/herdr-core`:** the background core (`hc`) that runs terminals and agents.
- **`herdrdev/herdr-app`:** the desktop app, v0.1.20, Apache-2.0, ~133k lines of Rust outside `vendor/`.

The two things you described live in **herdr-app**, so it is the reference for the desktop experience. I also cloned it, with its last 200 commits.

- **Code in a side tab.** herdr-app's default layout puts Files and Changes "beside the panes when open" (`defaults/AGENTS.md:186-188`). They are side panels that show a file preview and a diff next to the terminals. The TUI `herdr` has no code view at all.
- **"Design your own style with AGENTS.md".** On every start, herdr-app writes a 1,511-line `AGENTS.md` into its home folder. That file tells coding agents that "this folder is the Herdr app's whole interface, as files" and that requests like "make it warmer" are done "by editing these files or writing a mod" (`defaults/AGENTS.md:1-30`). The whole window is built from JavaScript mods and JSON layouts, redrawn live. See §3 for why it breaks.

The rest of this report covers the TUI where noted, because that is where the agent-detection logic lives.

---

## 1. Feature sets

### What an ADE needs
1. Agents running in the folder you choose. Nightkite is folder-first, like the Claude Code app: no worktree per agent; the agents create and switch branches themselves.
2. A real terminal per agent.
3. Knowing each agent's state: working, needs you, done or failed.
4. Being told when one needs you, and answering it fast.
5. Reading the code and diff it produced.
6. Getting the work back into `main`.
7. Surviving app restarts without killing agents.

Everything else is extra.

### Orca vs Herdr

| Area | Orca | Herdr |
|---|---|---|
| Form | Electron desktop app, plus mobile app and cloud services | TUI: one Rust binary, client plus headless server. App: a GPUI (Zed’s GPU UI framework) window over `hc`, with JS mods. |
| Size | ~3.9M lines of non-test TS (may include generated files); Bots + Orchestration alone are ~225k | ~293k lines of Rust |
| Worktrees | `git worktree add`, in `~/orca/workspaces` | `git worktree add/remove`, random branch names, `<dir>/<repo>/<slug>` |
| Terminals | xterm.js 6.1 beta + WebGL in the renderer; Rust PTY host daemon | libghostty-vt (Zig, vendored) in the server; ratatui draws |
| Agent state | Hooks POST to a loopback server; OSC 7501 fallback | Regex screen manifests (22 TOML files) + OSC title/7501; self-reporting for some agents |
| Agents | ~30 folders under `src/main` | 24 kinds |
| Code / diff | Monaco editor and diff in the main area; Markdown; notebooks | App: Files and Changes side panels (preview + diff) beside the panes. TUI: none. |
| Review | Line notes on diffs sent back to the agent; commit, push, PR drafting | No review or merge flow; a worktree dialog in the app |
| PR / issues | GitHub, GitLab, Gitea, Bitbucket, Azure DevOps, Linear, Jira | None |
| Remote | SSH, `orcad` server, cloud VMs, WSL | SSH remote, saved machines |
| Phone | Companion app over **Relay** | None (narrow "mobile" TUI layout) |
| Survives restart | Detached terminal daemon + "kept" provider relay daemon | Live handoff passes PTY file descriptors to the new server |
| Extras | Bots, Orchestration, chat UI, browser + Design Mode, computer use, AI Vault, speech-to-text, artifacts, MCP/skills, usage meters, plugins | Plugins, configurable sidebar tokens, copy mode, kitty graphics, sounds |

**Only Orca has:** the code and diff viewer, review notes, merge/PR flow, Relay and the phone app, chat UI, browser, Bots and Orchestration.

**Only Herdr has:** a UI made of agent-editable JS mods (app), usage telemetry on by default (app, `README.md:98`), a light core, PTYs that survive an upgrade through fd handoff, regex detection manifests, a client/server split with screen deltas, and a socket API with `agent wait --until`.

### Triage for Nightkite

**Core (v1)**
| Feature | Why |
|---|---|
| Folders: open a folder, run agents in it, show its branch read-only. No worktrees, branch pickers or setup scripts | The basic unit of the product. Agents already handle branching, so Nightkite stays out of git |
| **Chat view for Claude Code and Codex** (like the Claude app): folded tool calls, edit cards, plan, permission cards, a composer with mode, model and context. Chat and terminal are the same session; switch any time | The hero. Orca proves it (Agent SDK on the user's own `claude`; `codex app-server` for Codex). Terminals alone feel like a tmux skin |
| Two fixed panels: agents on the left, the folder's Files tree on the right; nothing swaps in place. The panels answer the active (or hovered) tab: an agent's tab brings forward the files it touched, a file's tab names the agent that edited it. Each file shows which agent is touching it and its changed state | Navigation every IDE has; with several agents in one folder it also answers "who is where" without a switch |
| Native terminal per agent | Both apps have it; "any command" agents are terminal-only |
| Claude Code, Codex and "any command" agents | Covers what you use; other CLIs run as plain commands |
| State: working, needs you, done, failed, idle | The whole point of supervising |
| "Needs you" on the agent's row and tile (a glyph and words, not a colour); the agent's tab shows the needs-you mark and the words "needs you" (no buttons in the toolbar); the request itself (a command to allow, questions to answer, a plan to approve) waits in the session; notifications; ⌘J jumps to the next one | Turns supervision into a queue instead of a hunt |
| Answer permission prompts from the tile (Claude Code via its blocking permission hook) | The most frequent interruption; structured, not keystroke injection |
| Tabs in the centre for sessions, files, Changes, search and archive, with a breadcrumb that starts from provenance (a file an agent wrote starts from that session). The overview of all agents is a pinned tab | Watch many, or work with one; IDE-style navigation without a second toolbar |
| Editor in the centre: code, Markdown (source / split / preview) and notebooks (cells, last saved outputs; no kernel in v1). When an agent writes to a file you have unsaved edits in, a banner offers Compare, Keep Mine or Take Agent's | Your hard requirement; basic functionality |
| Usage and rate-limit meters for Claude and Codex (5-hour and weekly windows, reset times) | Basic functionality; sources in architecture.md, "Chat sessions, usage, search and archive" |
| Search every session, archived ones too | Basic functionality; SQLite FTS5 over transcripts |
| Archive, never auto-delete: inactive sessions archive after a time you choose (Never, 1, 3, 7, 30 days); archived stay searchable; only you delete, optionally after a further period | Nothing is lost by default |
| Review: the folder's working-tree changes, each file labelled with the agent whose hooks reported editing it; notes sent back to the agent; "Ask agent to commit" (the agent commits, branches and opens PRs) | Getting work reviewed without Nightkite owning git |
| Agents survive app quit, crash and update (separate daemon) | Orca and Herdr both treat this as essential |
| Command palette, Settings, session restore | Table stakes |
| Auto-update (Sparkle, as in Glint); keep the Mac awake while agents work | Both apps have them; both are small |
| Relay (milestone 2, with an iOS companion): direct over LAN or Tailscale, or through `nightkite-relay`, a separate open-source server users host themselves | Your one must-keep from Orca, with no running costs for us |
| Tiny `nightkite` CLI (hooks, `nightkite new`, `nightkite open`) | Hooks need it; scripting comes almost free |

**Later**
| Feature | Why not now |
|---|---|
| SSH and remote hosts | Large surface: Herdr's remote attach is 6.2k lines, and remote is where both apps break most |
| Issue trackers (Linear, Jira…) and non-GitHub forges | `gh` covers PRs; integrations are plumbing-heavy |
| Cross-repo code search (ripgrep) | Easy to add once the editor exists |
| Running notebook kernels | Jupyter kernel management is its own project; v1 edits cells and shows saved outputs |
| A public relay we host | Only if bandwidth stays negligible; self-hosting comes first |
| Plugins | Only after the core API settles |
| Embedded browser | Large dependency (WebKit view plus tooling) |
| Theme import from Ghostty, Kitty and Warp | Settings polish |
| Sounds on state changes (Herdr) | Notifications cover it; a single option later |
| MCP server and skills management (Orca) | Agents manage their own MCP config; Nightkite shouldn't own it |
| Multiple accounts per agent (Orca) | Agents handle sign-in themselves |
| Port forwarding and localhost labels (Orca) | Only matters with remote hosts |
| Public socket API for agents to drive Nightkite (Herdr) | The `nightkite` CLI covers hooks; a fuller API waits for the core to settle |

**Leave out**
| Feature | Why |
|---|---|
| Bots and Orchestrator | Broken by design (section 3) |
| Computer use, speech-to-text, artifacts publishing, browser password import | Unrelated to supervising agents; heavy and security-sensitive |
| Telemetry on by default | Not needed for a personal tool |
| tmux-style prefix keys, kitty graphics, copy mode | TUI idioms; a native app has menus, selection and the system clipboard |
| Self-modifying appearance | Your requirement |
| Mod/plugin marketplaces; agents rewriting UI files | See §3; mods are trusted code that can run programs and fetch URLs (`herdr-app/docs/security.md:5`) |
| Windows, Linux, WSL, cloud VMs | macOS 26+ only |

**What you'd miss:** mostly Orca's PR, issue and forge integrations and remote/SSH. Both are in "later", not cut.

---

## 2. Orca's Relay

"Relay" means three different things in Orca's code. The one users see is **Orca Relay**: the phone app reaches your desktop from any network. The other two are internal (section 2.4).

### 2.1 What it does for the user
- Pair your phone once by QR code or `orca://pair?code=…`. A desktop sign-in is required for Relay.
- From then on the phone app sees your desktop's agents from anywhere. You can watch terminals, chat, approve, and start work if allowed.
- Neither side needs an open inbound port: both connect outbound to Orca's relay cells.
- On the same LAN or Tailscale the phone can upgrade to a direct connection.
- You can revoke a phone from the desktop's device list (`docs/site/content/docs/mobile.mdx:59-81`).

### 2.2 How it is built
**Cloud side** (`cloud/apps/relay`)
- One image runs as `director`, `cell` or `combined`.
- The director assigns a regional cell: `/v1/regions`, `/v1/assign`, `/v1/resolve`, plus ~40 admin routes.
- Cells splice WebSockets: phones on `/v1/connect/{relayHostId}`; desktops on `/v1/host/data/{connId}` and `/v1/host/control`.
- Storage is Postgres in production (~44 `relay_*` tables).
- There is also a Cloudflare Workers and Durable Objects variant (`cloud/apps/relay-edge`).
- Regions: us-central1 and asia-east2.

**Desktop side**
- `DesktopRelayService` runs in Electron main (`src/main/runtime/mobile-cloud-relay/desktop-relay-service.ts`).

**Pairing**
- The offer carries the host's Curve25519 key and a 43-character invite token, and expires in 10 minutes or less (`src/shared/remote-runtime/pairing/mobile-relay-pairing-offer.ts`).
- An invite allows 5 attempts.

**Authentication**
- Desktop: swaps its Orca cloud token for a 5-minute relay token, then answers a NaCl-box challenge with an HMAC proof.
- Phone: presents an invite token, or a resume token valid for 30 days.

**End-to-end encryption**
- X25519, then HKDF-SHA256 per direction, then secretbox with a counter nonce (`paired-e2ee-v2-key-schedule.ts`, `mobile-e2ee-v2-framing.ts`).
- The relay sees only sealed frames.

**Protocol limits**
- Splice state machine with 8 states.
- Close codes 4401, 4404, 4408, 4409, 4429 and 4503.
- 8 MiB maximum frame; 8 connections per host.
- Ping every 15 s, dead after 75 s.
- Splice watermarks of 64/256 KiB, hard cap of 4,096 frames (`cloud/packages/relay-contract/src/protocol-limits.ts`, `admission-budgets.ts`).

**Reconnects**
- Phone: jitter from 250 ms to 30 s; when the host is offline, 10 s doubling to 60 s.
- Desktop: 1 s up to 5 min.

**Size:** about 104k lines of relay code. `assignment-store.ts` alone is 9,838 lines.

### 2.3 Weak spots (with evidence)
| Weak spot | Evidence |
|---|---|
| Bufferbloat and drain stalls | Commit `833d6f79` replaced a fixed 10 s wedge timer and added a priority lane. Terminal output was queued behind itself. |
| Oversized frames kill reconnects | `protocol-limits.ts:4-6`: the 8 MiB cap exists because "oversized frames kill every reconnect" until the desktop paginates its catalogue. Big state goes over the wire as one frame. |
| Half-open sockets and parked reconnect loops | Earlier LAN path, `mobile/issue-5049-unresponsive-session-findings.md`: the loop parked after 12 tries (~6.5 min) and half-open sockets took ~28 s to detect. |
| Revocation isn't immediate when a host is offline | `mobile.mdx:79`. Credentials live in the cloud as well as on the host. |
| Requires an account and a hosted service | There is no self-hosted path for most people: director, cells, Postgres, an HMAC ingress proxy and an IAM fence broker. |
| Unfinished region correction | Off by default, with "RELEASE GATES REMAIN" (`docs/relay-region-correction/`); it links a findings file that isn't in the repo. |
| A HIGH CVE in the SQL proxy image | `cloud/docs/relay-security-2026-10-21.md:86` |

### 2.4 The other two "relays" (internal)
- **Provider relay ("kept relay").** A daemon owns agent processes so chats survive Orca quitting or updating. Output is spooled to disk, and a client reattaches from the last acknowledged line. Nightkite gets this for free from its daemon design (architecture §1).
- **SSH legacy relay.** Compatibility shims, scheduled for deletion on 15 Jan 2027. Ignore it.

### 2.5 Nightkite's Relay
Built to be at least as capable, more reliable, and native.

**Capabilities**
- Watch terminals and diffs.
- Answer permission prompts.
- Message agents.
- Start agents (later; off by default when it comes).

Two switches cover all devices: "Allow devices to connect" and "Let devices answer prompts" (Settings → Relay). Per-device permissions can come later if people need them.

**No account, keys only**
- Pairing is a QR code or four words carrying the Mac's static public key plus a one-time secret.
- Both screens show the same 4 digits to confirm.
- The Mac stores each device's key. Revoking deletes the key on the Mac, so it works at once, online or not.

**Encryption**
- Noise protocol (the `snow` crate, XX/IK patterns) end to end between `nightd` and the device.
- Hand-rolled framing like Orca's isn't needed.

**Paths, tried in order**
1. Direct: Bonjour `_nightkite._tcp` on the LAN, or the Mac's Tailscale address.
2. Through a relay.

QUIC (`quinn`) carries both paths, so a phone moving from Wi-Fi to cellular migrates its connection instead of reconnecting.

**The relay server is dumb**
- A separate open-source project, `nightkite-relay`: one stateless Rust binary (estimated at 1–2k lines) that splices two QUIC streams by an opaque routing token.
- No database and no accounts, unlike Orca's relay (Postgres, ~44 tables, hosted at `relay.onorca.dev`).
- **Users host it themselves**: a single binary or `docker run nightkite/relay` on any small VPS, home server or Tailscale node. Nightkite has no default server, so Relay costs us nothing to run. Settings → Relay: "Direct only" or "Through a relay" plus the server URL and a Test button.
- Because the relay only forwards sealed bytes, hosting a public one later is cheap (bandwidth only). We would do it only if usage shows it stays negligible.
- Abuse limits: per-token rate and bytes.

**Reliability (Orca's bugs, designed out)**
- **No bufferbloat.** A terminal stream sends screen *state*, not a byte log. When the link is slow, intermediate frames are dropped and the newest screen wins.
- **Credit-based flow control per stream**, so one busy agent can't starve the prompt stream. Prompts and permission answers have their own priority stream.
- **No oversized frames.** Everything is paginated or chunked at 64 KiB. A reconnect never sends one giant frame.
- **Resume, not reload.** Each subscription carries sequence numbers and a small acked replay ring, so a reconnect replays only what was missed. The Relay screen shows "212 frames replayed".
- **Fast dead-path detection.** QUIC keep-alive every 10 s, dead after 25 s, then immediate failover to the other path. The retry loop never parks while the app is in the foreground.

**Phone client**
- A SwiftUI iOS app sharing the Swift protocol package.
- "Needs you" push notifications while the phone is asleep need APNs, which needs our signing key, so a self-hosted relay can't send them by itself. Phase 2 of Relay: a tiny push forwarder we host (content-free wake-ups only), or local notifications while the app is connected.
- Another Mac connects using Nightkite itself.

---

## 3. Why Bots, Orchestrator and agent-written styling broke

### Orca Bots
**What they were meant to do**
- Named, long-lived agents with a home folder (`SOUL.md`, `MEMORY.md`, `memory/*.md`).
- Triggered by Slack, Linear, GitHub, schedules or webhooks through Orca Cloud.
- They delegate work to workers, track "Needs you" items, run group chats and a nightly memory tidy-up, and open PRs (`src/main/bots`, ~105k lines).

**Why they were fragile**
- **The guardrails are prompts.** The security doc admits "a model can still be fooled", that the default chat permission is "Full access", and that protection is mostly "rules the bot is given" (`docs/site/content/docs/bots/security.mdx`).
- **Long preambles of CLI recipes and quoting rules** paper over tooling problems (`bot-preamble.ts`; a memory grep that "crawled for an hour").
- **They depend on a cloud connector** that is long-polled with a wake WebSocket (`connector-poll-client.ts`).
- **They need eval harnesses that measure pass rates with Wilson intervals** (`src/cli/bot-orchestration-eval`). In other words, protocol compliance is statistical.

### Orca Orchestrator
**What it was meant to do:** a coordinator agent starts worker agents in worktrees (`orca orchestration worker-start …`). Workers report back with check, ask, send and task-update, and finish with exactly one `worker_done` (`worker-dispatch-preamble.ts`; ~120k lines).

**Why it broke: messages are typed into live TUIs.** Orca writes "You have N orchestration message(s)…" into the PTY, waits 500 ms and presses Enter (`mailbox/formatting/message-formatting.ts:222-237`, `mailbox-pointer-stage.ts:25`). Every failure mode follows from that:

| Failure | Evidence |
|---|---|
| Lost starts of large pastes | `terminal-agent-prompt.ts:128` |
| Windows corruption of long bracketed pastes | Reported by the subagent as #53937; not re-verified |
| Shell autopair widgets corrupt typed markers | #18059 |
| Double submits ("Enter may already have landed") | #16095 |
| Workers splice a second ID into their own `--from` | #14570 |
| Liveness can't be proven: "silence never proves a worker exited" | ~50 files under `workers/turn-stops` |
| Polling everywhere | coordinator 2 s, mail redrive 500 ms, run observer 250 ms |

**The shallow history doesn't show a single "broken" commit.** The case rests on the workaround volume above.

### Lessons for Nightkite
1. **Never automate by typing into a TUI.** Nightkite sends keystrokes only when you press keys, or send one note to an idle agent (confirmed by its echo). Prompts are answered through the agent's own hook protocol.
2. **No LLM-enforced protocols.** If a guarantee matters, code or the OS enforces it, not a preamble.
3. **No cloud dependency in the core.**
4. **If we revisit orchestration later,** use a structured channel (MCP or ACP) and give the coordinator tools, not a mailbox in the terminal.

### Herdr's agent-written styling (herdr-app)
**What it is meant to do**
- The window is drawn by **mods**: JavaScript run in an embedded QuickJS VM that describes GPUI elements.
- **Layouts** are JSON files arranging those mods.
- On every start, Herdr writes `AGENTS.md`, type files (`gpui-kit.d.ts`, `herdr.d.ts`) and default mods into its home folder.
- You ask your coding agent to "make it warmer" or "move the agents list to the right". The agent edits the files, and a file watcher reloads them within a second (`defaults/AGENTS.md:1-30`, `src/files.rs`).

**Why it breaks (evidence)**
| Problem | Evidence |
|---|---|
| Agents produce broken UI often enough that recovery is a core feature | "A broken edit keeps the last good version and reports the error" in `<name>.error` files. A hard-wired escape key (`ctrl-alt-shift-escape`) resets the layout, and "nothing can rebind it". A `herdr-app check` command must pass before calling a mod done, yet "it does not lay out the mod" (`defaults/AGENTS.md`, "Changing things safely"). |
| The UI is an API that must stay compatible with every agent-written copy | Recent commits are upgrade and compatibility fixes: `65b686a` (agent ages lost across the layout upgrade), `6c43e4b` (pins lost), `e45974c` (fingerprints vs downgrade), `2f9090d`, `8307c7a`/`b06a5e5` (legacy mod store imports). 138 of the last 200 commit subjects contain "fix". |
| The agent guide is enormous | 1,511 lines plus a 30 KB type file; `src/mods.rs` alone is 2,551 lines |
| A security hole by design | "A mod is trusted JavaScript running inside Herdr. It can run programs with your environment, fetch URLs and read files" (`docs/security.md:5`). Restyling the app means letting an agent write code that runs with your privileges on every start. |
| Performance lives in user-editable code | Files and Changes needed a fix to "use far less CPU on big repositories… stop while the window isn't focused" (`CHANGELOG.md:51`). |
| Updates fight customisations | You must "Duplicate a shipped layout or mod before changing its structure", or updates overwrite it (`README.md`). |

The TUI `herdr` shows the same strain in plain theming: `8734523` (unreadable on light terminals), `3f5032c`, and CHANGELOG entries for invisible rows.

**Nightkite's rule**
- Appearance is accent, theme and font size.
- Layout choices are a few native options (Grid/Focus).
- Nothing the app draws is loaded from files an agent can edit.

### State detection: what both projects learned
Herdr tried hooks for state and pulled back. Claude Code and Codex hooks now report only session identity, and Devin and Copilot stay screen-detected "because … hooks do not cover every permission cancellation and user interrupt transition" (`herdr/CHANGELOG.md:11, 618, 708`). Orca keeps hooks but lets OSC status override a hook that has been silent for 2 minutes.

So Nightkite treats hooks as **events** (a prompt appeared, a turn ended), never as the only source of **state**. Screen/OSC detection cross-checks every transition hooks are known to miss: interrupts, cancelled prompts and crashes.

---

## 4. How each app is built, and where it's heavy

### Orca
**Stack:** Electron 45, React 19, zustand 5, Tailwind 4, Vite 8, TypeScript 7, Node 24.

**Processes**
- Electron main, with 414 IPC handlers.
- A sandboxed renderer.
- Utility processes for the backend supervisor, speech-to-text and a worker host.
- A detached terminal daemon that holds `@xterm/headless` state.
- A relay-only daemon.
- A Rust PTY host (`native/orca-terminal-host`; `[u32 len][u8 kind][payload]` frames over a 0600 Unix socket with a token).
- A Rust file watcher sidecar (`notify`, 50 ms coalescing).

**Terminal rendering:** xterm.js 6.1 *beta* + WebGL addon, inside a Chromium renderer.

**Agent launch and state**
- CLI agents run in PTYs.
- Hooks POST to a loopback server. OSC 7501 is the fallback, and it wins over a hook that has been silent for 2 minutes (`src/main/agent-hooks/README.md`).
- Chat mode uses the Agent SDK, ACP or Codex app-server.

**Worktrees and git:** the git CLI, with status streamed from porcelain output.

**Persistence:** `node:sqlite` and atomic JSON snapshots.

**Where it's heavy**
| Problem | Evidence |
|---|---|
| Electron plus a ~2,800-package lockfile | 149 devDependencies |
| Polling | 112 `setInterval` calls in 107 files, including periodic session capture, a delivery watchdog, resource polling and a 1 s countdown clock |
| Re-render problems are chronic | Lint "ratchets" exist against them: `check:whole-hot-map-selector-ratchet`, `check:host-list-render-ratchet`, `check:whole-workspace-map-walk-ratchet`; 186 files import zustand |
| Several 16 MiB buffers per agent or session | Cold-restore cache, provider spool, write queue |
| Terminal state held in JavaScript heaps | A comment warns that eviction-exempt panes "can dominate heap" |
| Defensive machinery | A hang watchdog, perf-notices and `audit:perf` exist because main-thread stalls happen |

### Herdr
**Stack:** Rust, ratatui, crossterm, tokio, interprocess, patched portable-pty, bincode; libghostty-vt via Zig.

**Processes:** a background server owns the PTYs, and TUI clients attach (tmux-like). The server streams surface deltas, and each client draws.

**Terminal:** libghostty-vt parses each pane in the server; ratatui renders into your outer terminal.

**Agent launch and state**
- Herdr types the agent's command into an idle shell pane, then detects the agent by foreground process group.
- State comes from regex manifests run against the bottom of the screen, plus OSC sequences.
- Some agents self-report over the socket.
- For Claude Code and Codex, hooks are now used only to capture the session ID. State comes from the screen.

**Worktrees:** clean argv builders around `git worktree` (`src/worktree.rs`). Nightkite does not use worktrees (folder-first), so this is not reused.

**IPC**
- Public: newline-delimited JSON over a Unix socket.
- Private: u32-length-prefixed bincode, protocol version 22.

**Persistence:** `session.json` written atomically, plus up to 48 snapshots. Live handoff passes PTY file descriptors to a new server binary.

**Where it's heavy**
| Problem | Evidence |
|---|---|
| Fixed per-pane detection ticks | 300/500 ms per pane, though skipped when the screen hasn't changed (`src/pane.rs:2925`) |
| More fixed timers | 5 s process rechecks; a 250 ms accept poll for new clients (`headless.rs:167`); 1.5 s git refresh |
| One OS thread and one tokio task per pane | Hidden panes still parse everything |
| 10 MB scrollback per pane by default | — |
| The per-client queue was unbounded until 19 Nov | `4898729` capped it at 64 MiB |
| A crash-prone single process | Crash on a link cursor move (`e97c344`); a hung clipboard helper froze the app (`de8503c`) |
| Detection drift | Most recent fixes are regexes chasing agent UI changes |

---

## 5. Licences and what we may reuse

| Code | Licence | What it allows |
|---|---|---|
| Orca (root, including `cloud/`) | MIT, © 2026 Lovecast Inc. | Reuse and port anything, including commercially. Keep the copyright and licence notice in our notices file. |
| Orca: `heic-to` | LGPL-3.0 | Don't copy it. We don't need it. |
| Orca: Geist font, VS Code themes, SCOWL | Their own licences | Visual or irrelevant; not reused. |
| Herdr (`herdr`, `herdr-app`, `herdr-core`) | Apache-2.0 | Reuse, port and relicense within our closed or open app. We must keep the licence and notices, state changes in modified files, and include a NOTICE if one exists (there is none). Patent grant included. |
| Herdr: vendored libghostty-vt | MIT (Mitchell Hashimoto and Ghostty contributors) | Free to use with notice |
| Herdr: vendored portable-pty | MIT (Wez Furlong) | Free to use with notice |

**Worth taking, with attribution in an Open Source Notices file**
| Source | What | How |
|---|---|---|
| Herdr | `src/detect/manifests/*.toml` and the matching rules in `src/detect/manifest.rs` | Port as a fallback detector for agents without hooks. Apache-2.0: mark ported files. |
| Herdr | The porcelain status parser; `src/agent_resume.rs` session-ID resume; the atomic writer and snapshot rotation | Port the logic |
| Herdr | macOS foreground-process probing (`src/platform/macos.rs`) | Port the logic |
| Orca | Hook payload shapes and the OSC 7501 status protocol | Compatible, so agents configured for one work with Nightkite |
| Orca | Relay limits and lessons (frame caps, watermarks, retry schedules) | As references only. Nightkite's Relay is a new design. |
| Orca | `native/orca-terminal-host` framing ideas | Reference |

Nothing visual is reused: no layouts, icons, colours or copy.

---

## 6. Backend pieces: port, or replace with something faster

| Job | Orca | Herdr | Nightkite (Rust) |
|---|---|---|---|
| PTY | Rust host, or node-pty | portable-pty (patched) | `rustix`/`nix` `openpty` + `posix_spawn` directly; one `kqueue` loop for all PTYs instead of a thread per pane |
| VT parsing and terminal state | xterm.js (renderer) + `@xterm/headless` (daemon) | libghostty-vt (Zig) | `alacritty_terminal`: pure Rust, cargo only, no Zig. libghostty-vt is the upgrade path if we hit parser gaps. |
| Rendering | WebGL in Chromium | ratatui | Native Metal grid renderer in Swift (architecture §2) |
| File watching | Rust sidecar (`notify`) + `@parcel/watcher` | Polling git status | FSEvents through `notify`, one stream per repo, coalesced 50 ms, in the daemon |
| Git status, diff, blobs | git CLI | git CLI, polled every 1.5 s | `gix` for status, refs, blobs and diffs, triggered by FSEvents not timers. Nightkite only reads git (branch, status, diffs); agents do the writing. |
| Diffs | Monaco | none | `imara-diff` (histogram), word-level diffs on demand |
| Highlighting | Monaco tokenizers | none | `tree-sitter` + `tree-sitter-highlight` in the daemon, visible range first |
| State detection | Hooks + OSC 7501; 2 min override | 300–500 ms regex ticks | Hooks first (blocking permission hook for Claude Code); OSC 9/777/7501; Herdr-style manifests run *on output events*, not on timers |
| Persistence | node:sqlite + JSON | JSON snapshots | `rusqlite` (WAL): folders, agents and settings in one file; scrollback in compressed per-agent spill files |
| IPC | Electron IPC, 414 handlers | bincode over Unix socket | Length-prefixed frames over a Unix socket: binary for screen deltas, JSON for control (architecture §1) |
| Relay | ~104k lines of TS + Postgres | none | `quinn` + `snow`, a stateless relay binary |
| Hook server | Loopback HTTP | Socket API | `nightkite hook` CLI writing to the daemon's socket; no HTTP server |
