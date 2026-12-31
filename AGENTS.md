# Working on Nightkite

Nightkite is a native Mac app for running coding agents (Swift, AppKit and SwiftUI), with a background service that owns the sessions (`nightd`, Rust) and an iPhone companion. [README.md](README.md) says what it does and what each folder is; this file is what you need to change it.

## Set up

macOS 26 or later on Apple silicon, Xcode 27, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and Rust from [rustup](https://rustup.rs).

```bash
git submodule update --init --recursive       # Packages/NightKit and core/nightkite-relay
rustup target add aarch64-apple-ios           # only for the iPhone app
xcodebuild -downloadComponent MetalToolchain  # the terminal's shaders
```

## Build and test

Run the narrowest check while you work, then the full build before you open a PR.

| You changed | Run |
| --- | --- |
| `core/` | `cargo test --locked -p nightd` (or `night-proto`, `night-remote`), then `cargo test --locked --workspace` |
| `Packages/Shuttle` | `cargo build --locked -p nightd`, then `swift test --package-path Packages/Shuttle` |
| `Packages/Phone` | `cargo build --locked -p nightd`, then `swift test --package-path Packages/Phone` |
| `Sources/Nightkite` | the Debug build below |
| Anything, before a PR | `NIGHTKITE_NO_PHONE=1 ./build.sh`, and `./build.sh phone` if the iPhone app or anything it uses changed. CI runs both. |

```bash
xcodebuild -project Nightkite.xcodeproj -scheme Nightkite -configuration Debug -derivedDataPath build/DerivedData \
  -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO build -quiet
```

- The Swift tests talk to a real `target/debug/nightd`, so build it first or they test an old one.
- Without `CODE_SIGNING_ALLOWED=NO`, Debug signs with the maintainer's team. In Xcode, choose your own team, and don't commit that change.
- `build.sh` signs with your Apple Development certificate if you have one, else ad hoc. It replaces `build/Nightkite.app`, so quit that copy first. `./build.sh release` is for the maintainer.

## How it fits together

- **`nightd` owns everything that outlives a window**: terminals, chats, the session store, search, Relay. The app is a client on a Unix socket, so agents keep running when it quits. State that must survive a relaunch belongs in `nightd`.
- **The protocol is written twice, by hand**: `core/night-proto/src/lib.rs` in Rust and `Packages/Shuttle/Sources/Shuttle/Protocol.swift` in Swift. Change both together, and on every wire change raise `PROTOCOL_VERSION` (Rust) and `Wire.protocolVersion` (Swift) to the same number.
- **Paired phones are less trusted than the Mac.** `core/nightd/src/relay.rs` decides which messages a device may send. Don't let a new one through without a reason you can put in the PR.
- **Nightkite only reads git.** It shows branches, status and diffs. It never commits, switches branches or pushes; the agents do that.
- **No telemetry, and no network calls** beyond the update check, Relay, and reading GitHub through the user's own `gh` while they look at pull requests (never in the background). See [SECURITY.md](SECURITY.md).

[docs/architecture.md](docs/architecture.md) has the reasoning. It began as a plan, so some crates and flags it names were never built: where it disagrees with the code, trust the code.

## Code

- Match the file you're in. Lines run long and comments are short, saying why. **Don't run `cargo fmt` or a Swift formatter**: the code isn't formatted with one, and the diff would bury your change.
- Every `.swift`, `.rs`, `.metal`, `.sh`, `.py` and `.h` file starts with an `SPDX-License-Identifier: Apache-2.0` comment (after the `#!` line, if it has one). `build.sh` fails without it.
- New files under `Sources/` are picked up by themselves. After editing `project.yml`, run `xcodegen` and commit the regenerated `Nightkite.xcodeproj`. Never edit the project by hand.
- Think twice before adding a dependency. If you change `nightd`'s, commit `Cargo.lock` and run `scripts/acknowledgements.py`, or the build fails.
- A behaviour change in `nightd` gets a test. `core/nightd/tests/socket.rs` starts a real daemon on a temporary socket, with small scripts standing in for the agents, so no test needs a real Claude or an account.

## Interface

- Controls, colours, spacing and motion come from [NightKit](https://github.com/Patels-Labs/NightKit), which follows the [Glass & Motion](https://github.com/Patels-Labs/glint/blob/main/docs/design-system.md) spec. Use its controls and tokens rather than drawing your own or typing in numbers. If something is missing, add it to NightKit.
- Every control works from the keyboard and has a VoiceOver label. Animations honour Reduce Motion.
- Words in the app are plain and short, with curly quotes (’ “ ”).
- Look at what you changed, in light and dark. The app can photograph itself without Screen Recording permission. After the Debug build above, do it from a copy with its own name and home, so it never touches the real Nightkite's settings or sessions:

```bash
mkdir -p /tmp/nk && rm -rf /tmp/nk/Nightkite.app
cp -R build/DerivedData/Build/Products/Debug/Nightkite.app /tmp/nk/
plutil -replace CFBundleIdentifier -string dev.nightkite.agent /tmp/nk/Nightkite.app/Contents/Info.plist
codesign --force --deep --sign - /tmp/nk/Nightkite.app
NIGHTKITE_HOME=/tmp/nk /tmp/nk/Nightkite.app/Contents/MacOS/Nightkite --snapshot /tmp/nk/out.png --snapshot-appearance dark
pkill -f /tmp/nk/Nightkite.app/Contents/Helpers/nightd   # the copy's own daemon, which outlives it
```

`Sources/Nightkite/App/Snapshot.swift` lists the other flags: Settings pages, popovers, the palette, frames of an animation. Put pictures in the PR when the change is visible.

## Don't disturb the real Nightkite

You may be running inside it. The person you work for may have it open, with agents at work.

- Never kill `nightd` or `Nightkite` by name alone. Stop only what you started, by pid or by its full path. (`./build.sh run` quits every running Nightkite.)
- Launch only a copy like the one above. Its home must be a short path, since the socket's path has to fit in 103 bytes. A plain Debug build has its own daemon but shares the installed app's settings.
- Don't touch `~/Library/Application Support/Nightkite` or `~/.claude`.

## The other two repos

`Packages/NightKit` and `core/nightkite-relay` are git submodules with their own repos, licences (MIT) and `AGENTS.md`. Change them with a PR there first. Once it merges, a PR here moves the submodule to that commit. Don't point a submodule at a commit that isn't on its `main`.

## Pull requests

**Read [CONTRIBUTING.md](CONTRIBUTING.md) before you commit or open a PR, and follow it.** It applies to PRs you open for someone. For you, that means:

- **A person has to try the change before the PR is opened.** Tell them exactly what to run and what to look for, and wait. Never write that someone tested something unless they told you they did.
- **For a change to the interface, ask whether it's been discussed**, and whether it belongs in NightKit. If it hasn't been, help them write the issue before you open a PR.
- **For a change to the interface or Relay, measure a Release build** and put the numbers in the PR. Never estimate them.
- **Commit as you go**, one piece of work at a time, not the whole PR at the end.
- **Write a short description for a person**: what changed, why, what was tested and what wasn't. Don't list files or retell the diff.

And for the PR itself:

- Work on a branch; `main` only takes PRs. Keep each PR to one thing.
- **The title is a [Conventional Commit](https://www.conventionalcommits.org)**, because releases and their notes are written from it: `feat: choose the starting model in New Agent`. `feat`, `fix` and `perf` reach users' release notes, so say what changed for them. Use `docs`, `chore`, `ci`, `refactor` or `test` for the rest, and `!` for a breaking change.
- To word the release note yourself, put `Release note: <text>` on its own line in the description, or `Release note: none` to leave it out.
- Say what you ran and what you couldn't check.
- Leave the version, `CHANGELOG.md` and the release PRs alone: release-please does those.
- Never commit secrets. Workflows for PRs get none, so don't add `pull_request_target` or pass secrets to a `pull_request` job.
- Report security problems privately, as [SECURITY.md](SECURITY.md) says, not in a PR or an issue.
