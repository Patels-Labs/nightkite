// SPDX-License-Identifier: Apache-2.0
import NightKit
import Shuttle
import SwiftUI

/// The sidebar's Relay row, under the usage meters: whether devices can connect and who's here. It opens a popover
/// to turn Relay on, pair a device, and see or remove the paired ones (all of Settings → Relay, minus the server).
struct RelayRow: View {
    let daemon: Daemon
    @State private var shown = false

    var body: some View {
        let relay = daemon.relay
        Button { shown.toggle() } label: {
            HStack(spacing: Space.s8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(shown ? AnyShapeStyle(Ink.ink.color) : AnyShapeStyle(.primary))
                    .frame(width: 16)
                Text("Relay")
                Spacer(minLength: 0)
                Text(Self.status(relay)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            .nightText(.body)
            .padding(.horizontal, Space.s12)
            .frame(height: 34)
        }
        .buttonStyle(RowButtonStyle(selected: shown))
        .popover(isPresented: $shown, arrowEdge: .trailing) { RelayPopover(daemon: daemon) }
        // A device asking to pair brings the popover up, so its digits can be compared wherever you are.
        .onChange(of: daemon.pairing) { if daemon.pairing != nil { shown = true } }
        .task { if Snapshot.relay { try? await Task.sleep(for: .seconds(1)); shown = true } }
        .help("Relay: your iPhone and other devices")
        .accessibilityLabel("Relay, \(Self.status(relay))")
    }

    /// In a few words: off, who's connected, or how many are paired.
    static func status(_ relay: Daemon.Relay?) -> String {
        guard Phone.released else { return "Coming soon" }
        guard let relay, relay.connect else { return "Off" }
        let online = relay.devices.filter(\.online)
        if let first = online.first { return online.count == 1 ? "\(first.name) · connected" : "\(online.count) connected" }
        return switch relay.devices.count {
        case 0: "Pair a device"
        case 1: "1 device"
        case let n: "\(n) devices"
        }
    }
}

private struct RelayPopover: View {
    let daemon: Daemon
    @State private var problem: String?

    var body: some View {
        let relay = daemon.relay
        let connect = relay?.connect ?? false
        VStack(alignment: .leading, spacing: Space.s12) {
            if !Phone.released {
                Text(Phone.note).nightText(.footnote).fixedSize(horizontal: false, vertical: true).padding(.horizontal, Space.s12)
            }
            HStack {
                Text("Relay").nightText(.headline)
                Spacer(minLength: 0)
                NightSwitch("Relay", isOn: Binding(get: { connect }, set: { on in Task { problem = await daemon.failure(.relaySet(connect: on)) } }))
                    .disabled(!Phone.released)
            }
            if connect && Phone.released {
                RelayPairing(daemon: daemon, problem: $problem)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
                    .transition(.opacity)
            }
            if let problem { Text(problem).nightText(.footnote).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            let devices = relay?.devices ?? []
            if !devices.isEmpty && Phone.released {
                VStack(alignment: .leading, spacing: Space.s4) {
                    Text("Devices").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).padding(.horizontal, Space.s12)
                    VStack(spacing: 0) {
                        ForEach(devices, id: \.key) { device in
                            HStack(spacing: Space.s8) {
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(device.name)
                                    Text(device.online ? "Connected now" : "Paired \(Date(timeIntervalSince1970: TimeInterval(device.added)).nightDay)")
                                        .nightText(.footnote).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                Button("Remove") { Task { problem = await daemon.failure(.relayForget(key: device.key)) } }
                                    .destructiveButton(small: true)
                                    .accessibilityLabel("Remove \(device.name)")
                            }
                            .padding(.horizontal, Space.s12)
                            .frame(height: 42)
                        }
                    }
                    .padding(.vertical, Space.s4)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
                }
            }
            Text("Same network or Tailscale: devices connect directly. Elsewhere: through a relay you host yourself, set in Settings. Everything is end-to-end encrypted.")
                .nightText(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Space.s12)
        }
        .nightText(.body)
        .padding(Space.s16)
        .frame(width: 380)
        .animation(Motion.smooth.animation, value: connect)
    }
}
