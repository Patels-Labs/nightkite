# Privacy

Nightkite, for Mac and iPhone, collects nothing. There's no account, no analytics, no advertising and no tracking, and nothing you do in it reaches its developer.

## On your Mac

- Your sessions stay on your Mac, in Nightkite's store and the agents' own files.
- Nightkite checks GitHub for updates, which you can turn off in Settings › About. GitHub sees that request as it would any visit.
- While you look at a folder's pull requests, Nightkite reads them from GitHub through GitHub's own tool, `gh`, with your sign-in there. It never sees your token, never asks in the background, and doesn't save what it reads. Pictures in a pull request load, from wherever they're kept, only when you click them.
- The agents you run (Claude Code and others) talk to their makers' services, under those makers' terms and privacy policies, as they would in your terminal.

## On your iPhone

- The app talks only to the Mac you paired it with. What it shows, and what you send to your agents, goes between the two, end-to-end encrypted.
- On the same network it connects directly. Elsewhere it goes through Tailscale, or a relay server you set up yourself. A relay server can't read what passes through: it sees encrypted data, your Mac's public key, and the addresses and timing of connections.
- The camera is used only to read the pairing code. No picture is kept or sent.
- Photos you attach to a message go to your Mac, for your agent. The app sees only the ones you pick.
- The pairing key is kept in this iPhone's Keychain and never leaves it. Forget This Mac removes the Mac from the app. To stop this iPhone from connecting for good, remove it on your Mac in Settings › Relay.
- The demo runs entirely on your iPhone.

If you've chosen to share analytics with app developers in iOS or macOS, Apple may give us anonymous crash reports. That's Apple's setting, under its privacy policy.

## Questions

Open an issue at [github.com/Patels-Labs/nightkite](https://github.com/Patels-Labs/nightkite/issues). For anything private, use [SECURITY.md](SECURITY.md). If this policy changes, the change is in this file's history.
