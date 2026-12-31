# Nightkite

**A Mac app for working with coding agents.** Open a project folder and run Claude Code, or any agent that speaks ACP, side by side in it, as a chat or in its terminal. Review what they changed, answer what they ask, and pick it up again from your phone.

![Nightkite: Claude asks to run a command in a chat, beside the project’s other agents and the files they changed](docs/screenshot.png)

## What it does

- **Agents in your folders.** Start Claude Code, or an ACP agent (Antigravity, Gemini CLI, GitHub Copilot, OpenCode, or one you add), in any folder. Each session is a chat or its real terminal, and you can switch between the two at any time. The agents branch and commit as they would in your terminal: Nightkite shows the branch and never moves you onto another.
- **A chat that keeps up.** Models and effort, permission modes (Shift-Tab), `/` commands, `@` files, image and file attachments, the context window, thinking, plans, and edits with their diffs. Messages queue while the agent works.
- **Nothing gets missed.** A tab says when an agent needs you, ⌘J goes to the next one, and asks are answered where they are. The overview shows every session in the folder at once.
- **Review in one place.** Every change in the folder, with which agent made it. Leave notes for the agent, or ask it to commit.
- **The repository's history, as a graph.** Every branch and merge in the folder. Pick a merge to light up the commits it brought in, or any commit to read what it changed. Double-click one to open it, or the pull request it merged, on GitHub.
- **Pull requests, without the browser.** The folder's pull requests on GitHub, those waiting on your review first. Open one to read what's said, how its checks went, and its changes with the comments on their lines. It needs GitHub's command line tool, [gh](https://cli.github.com), signed in.
- **An editor in the middle.** Code with syntax highlighting, Markdown with a preview, and Jupyter notebooks, kept in step with the agents' edits.
- **Your history stays.** Search every past session. Sessions are archived after a time you choose, and only deleted when you say so.
- **Usage at a glance.** Claude's rate limits and resets, in the sidebar.
- **Relay.** Pair your iPhone with a QR code to watch and answer your agents away from your desk: directly on the same network or Tailscale, or through a relay server you host. It's end-to-end encrypted. (The iPhone app isn't released yet.)

## Requirements

- macOS 26 on Apple silicon.
- An agent: [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`), or an [ACP](https://agentclientprotocol.com) agent. Nightkite finds agents on your `PATH` and tells you how to install one that's missing. Codex works in its terminal view.

## Install

Download the latest `Nightkite-<version>.dmg` from [Releases](https://github.com/Patels-Labs/nightkite/releases), open it, and drag Nightkite to Applications. It's signed and notarized, and it updates itself (Nightkite › Check for Updates…).

## Privacy

Nightkite has no accounts and no telemetry. It sends nothing anywhere apart from checking GitHub for updates, which you can turn off, and asking GitHub for pull requests while you're looking at them. Your sessions stay on your Mac; the agents talk to their own services, as they do in your terminal. Relay is off until you turn it on, and it seals everything end to end. More in [SECURITY.md](SECURITY.md).

## Problems and ideas

Help › Report a Problem… opens a new issue with your versions filled in. Please report security problems privately: see [SECURITY.md](SECURITY.md).

## Build it yourself

You need Xcode 27, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and Rust (via [rustup](https://rustup.rs)).

```bash
git clone --recurse-submodules https://github.com/Patels-Labs/nightkite.git
cd nightkite
xcodegen                   # writes Nightkite.xcodeproj from project.yml
./build.sh                 # tests the Rust core, builds Nightkite.app, runs its self-test → build/Nightkite.app
```

> [!WARNING]
> **The iPhone app and the relay server are alpha.** You can build and run them yourself, at your own discretion: they aren't stable yet, and we can't take responsibility for problems you run into with them. Relay stays greyed out in the Mac app until the iPhone app is released; to try it with your own build, set `Phone.released` to `true` in `Sources/Nightkite/Settings/RelayPairing.swift`.

`./build.sh release` makes the signed, notarized DMG (it needs a Developer ID certificate and a notarytool profile). Open `Nightkite.xcodeproj` to work in Xcode: Debug builds use their own background service, so they never touch the Nightkite you use day to day.

### What's where

| Path | What it is |
| --- | --- |
| `Sources/Nightkite` | The Mac app (SwiftUI) |
| `Sources/NightkitePhone`, `Packages/Phone` | The iPhone app |
| `Packages/NightKit` | The design system: [its own package](https://github.com/Patels-Labs/NightKit) |
| `Packages/Shuttle` | The app's client for nightd's protocol |
| `core/nightd` | The background service: sessions, terminals, chats, search, Relay (Rust) |
| `core/night-proto` | The protocol between app and service |
| `core/night-remote` | The phone's end of Relay |
| `core/nightkite-relay` | The relay server: [its own repo](https://github.com/Patels-Labs/nightkite-relay) |
| `docs/architecture.md` | How it all fits together |

Sessions live in nightd, not the app: quit Nightkite and your agents keep running, then pick up where they were when you reopen it.

## License

Nightkite is licensed under the [Apache License 2.0](LICENSE). Fork it, change it, ship it, sell it. If you distribute it or a work based on it, open or closed, keep the [NOTICE](NOTICE) file with it so Nightkite stays credited. The license doesn't cover the Nightkite name or icon: a fork needs its own.

NightKit and nightkite-relay, in their own repos, are MIT.
