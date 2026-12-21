// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import Shuttle
import SwiftUI

/// Settings → Relay: the two switches, the relay server, pairing a device (its code, then the 4 digits to compare),
/// the paired devices.
struct RelayPage: View {
    let daemon: Daemon
    @State private var problem: String?
    /// The relay server as typed, sent when you press Return or leave the field.
    @State private var server = ""
    /// What was wrong with the address typed, until it's typed again.
    @State private var serverProblem: String?
    @FocusState private var typing: Bool

    var body: some View {
        let relay = daemon.relay
        let connect = relay?.connect ?? false

        Group {
            if !Phone.released {
                SettingsGroup(title: "iPhone App") {
                    SettingsRow(label: "Coming soon", detail: Phone.note) { EmptyView() }
                }
            }
            Group { content(relay, connect) }.disabled(!Phone.released)
        }
            .animation(Motion.smooth.animation, value: connect)
            // Relay went off (here, or by a restart of Nightkite's core): what went wrong goes too.
            .onChange(of: connect) { if !connect { problem = nil } }
            .onDisappear { problem = nil }
            .onChange(of: relay?.server, initial: true) { server = relay?.server ?? "" }
    }

    @ViewBuilder private func content(_ relay: Daemon.Relay?, _ connect: Bool) -> some View {
        SettingsGroup(title: "Access", foot: [problem, listening(relay)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")) {
            SettingsRow(label: "Allow devices to connect", detail: "See your agents, terminals and changes from your iPhone") {
                NightSwitch("Allow devices to connect", isOn: Binding(get: { connect }, set: { on in Task { problem = await daemon.failure(.relaySet(connect: on)) } }))
            }
            SettingsRow(label: "Let devices control agents", detail: "Chat, answer prompts, type into terminals and start agents") {
                NightSwitch("Let devices control agents", isOn: Binding(get: { relay?.answer ?? false }, set: { on in Task { problem = await daemon.failure(.relaySet(answer: on)) } }))
            }
            .disabled(!connect)
        }

        SettingsGroup(title: "Relay Server", foot: serverProblem ?? reach(relay)) {
            SettingsRow(label: "Address", detail: "For devices away from this Mac’s network") {
                TextField("Relay server address", text: $server, prompt: Text(verbatim: "token@relay.example.com:7348"))
                    .labelsHidden()
                    .focused($typing)
                    .quietField()
                    .onSubmit(saveServer)
                    .onChange(of: typing) { if !typing { saveServer() } }
                    .onChange(of: server) { serverProblem = nil }
                    .frame(width: 260)
            }
        }

        if connect {
            SettingsGroup(title: "Pair a Device") { RelayPairing(daemon: daemon, problem: $problem) }
                .transition(.opacity)
        }

        SettingsGroup(title: "Devices", foot: "Same network or Tailscale: devices connect directly. Elsewhere: through a relay you host yourself. Everything is end-to-end encrypted.") {
            let devices = relay?.devices ?? []
            if devices.isEmpty {
                SettingsRow(label: "No devices yet", detail: connect ? "Pair one above" : "Allow devices to connect, then pair one") { EmptyView() }
                    .foregroundStyle(.secondary)
            }
            ForEach(devices, id: \.key) { device in
                SettingsRow(label: device.name, detail: device.online ? "Connected now" : "Paired \(Self.date(device.added))") {
                    Button("Remove") { Task { problem = await daemon.failure(.relayForget(key: device.key)) } }
                        .destructiveButton(small: true)
                        .accessibilityLabel("Remove \(device.name)")
                }
            }
        }
    }

    private func saveServer() {
        let typed = server.trimmingCharacters(in: .whitespaces)
        guard typed != (daemon.relay?.server ?? "") else { return }
        Task {
            if case let .error(message) = await daemon.request(.relaySet(server: typed)) {
                serverProblem = "That address won’t work: \(message)."
            }
        }
    }

    private func reach(_ relay: Daemon.Relay?) -> String {
        let how = "Without Tailscale, devices away from home connect through nightkite-relay, run on a server you host. Paste what it prints."
        guard let relay, relay.server != nil else { return how }
        guard relay.connect else { return "Used while devices are allowed to connect." }
        if relay.reached { return "Connected. Devices can reach this Mac through it." }
        if let problem = relay.problem { return "Can’t reach it: \(problem)." }
        return "Connecting…"
    }

    private func listening(_ relay: Daemon.Relay?) -> String {
        guard let relay, relay.connect else { return "" }
        guard let port = relay.port else { return "Nightkite couldn’t listen for devices. Another app may be using port 7347." }
        return "Listening on port \(port)."
    }

    private static func date(_ unix: UInt64) -> String {
        Date(timeIntervalSince1970: TimeInterval(unix)).formatted(date: .abbreviated, time: .omitted)
    }
}
