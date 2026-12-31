# Security

Nightkite runs coding agents on your Mac and, if you turn Relay on, lets your phone reach them. Problems in either matter.

## Reporting

Please report security problems privately, through [GitHub's private vulnerability reporting](https://github.com/Patels-Labs/nightkite/security/advisories/new), not in a public issue. Say what you found, how to reproduce it, and what someone could do with it. You'll hear back within a few days.

## What's in scope

- **Nightkite and nightd:** the app and its background service, including the local socket and the session store.
- **Relay:** pairing (the QR code and the 4 digits), the Noise handshakes, what a paired device can do, and anything that lets someone reach your Mac without pairing.
- **[nightkite-relay](https://github.com/Patels-Labs/nightkite-relay):** the self-hosted relay server.

The agents themselves (Claude Code, ACP agents) are their makers' software: report their problems to them.

## How Nightkite handles what's yours

- **No telemetry.** Nightkite itself sends nothing anywhere, apart from checking GitHub for updates (which you can turn off) and, while you're looking at pull requests, reading them from GitHub through your own `gh`, whose token it never sees: no analytics, no crash reports, no accounts. The agents talk to their own services, as they would in your terminal.
- **Your sessions stay on your Mac**, in Nightkite's store and the agents' own files.
- **Relay is end-to-end encrypted** with Noise. A relay server sees sealed bytes, your Mac's public key, and the addresses and timing of connections: nothing readable. Relay is off until you turn it on.
