import AppKit
import CoreImage.CIFilterBuiltins
import LoomKit
import Shuttle
import SwiftUI

/// Settings → Relay: the two switches, the relay server, pairing a device (its code, then the 4 digits to compare),
/// the paired devices.
struct RelayPage: View {
    let daemon: Daemon
    @State private var offer: Offer?
    @State private var problem: String?
    /// The relay server as typed, sent when you press Return or leave the field.
    @State private var server = ""
    /// What was wrong with the address typed, until it's typed again.
    @State private var serverProblem: String?
    @FocusState private var typing: Bool

    struct Offer: Equatable { let url: String, expires: Date }
    /// What the pairing group shows next fades in; what it showed goes at once, so the two never overlap while the
    /// group changes height.
    private static let swap = AnyTransition.asymmetric(insertion: .opacity, removal: .identity)

    var body: some View {
        let relay = daemon.relay
        let connect = relay?.connect ?? false

        Group { content(relay, connect) }
            .animation(Motion.smooth.animation, value: connect)
            // Relay went off (here, or by a restart of Loom's core): its code is gone, and so is what went wrong.
            .onChange(of: connect) { if !connect { offer = nil; problem = nil } }
            .onChange(of: daemon.pairing) { _, now in
                if let now { AccessibilityNotification.Announcement("\(now.name) wants to connect").post() }
            }
            .onDisappear { problem = nil }
            .onChange(of: relay?.server, initial: true) { server = relay?.server ?? "" }
    }

    @ViewBuilder private func content(_ relay: Daemon.Relay?, _ connect: Bool) -> some View {
        SettingsGroup(title: "Access", foot: [problem, listening(relay)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")) {
            SettingsRow(label: "Allow devices to connect", detail: "See your agents, terminals and changes from your iPhone") {
                Toggle("Allow devices to connect", isOn: Binding(get: { connect }, set: { on in
                    if !on { offer = nil }
                    send(.relaySet(connect: on))
                }))
                .toggleStyle(.switch).labelsHidden()
            }
            SettingsRow(label: "Let devices control agents", detail: "Chat, answer prompts, type into terminals and start agents") {
                Toggle("Let devices control agents", isOn: Binding(get: { relay?.answer ?? false }, set: { send(.relaySet(answer: $0)) }))
                    .toggleStyle(.switch).labelsHidden()
            }
            .disabled(!connect)
        }

        SettingsGroup(title: "Relay Server", foot: serverProblem ?? reach(relay)) {
            SettingsRow(label: "Address", detail: "For devices away from this Mac’s network") {
                TextField("Relay server address", text: $server, prompt: Text(verbatim: "token@relay.example.com:7348"))
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .focused($typing)
                    .onSubmit(saveServer)
                    .onChange(of: typing) { if !typing { saveServer() } }
                    .onChange(of: server) { serverProblem = nil }
                    .padding(.horizontal, Space.s8)
                    .padding(.vertical, Space.s4)
                    .frame(width: 260)
                    .background(.primary.opacity(0.08), in: Capsule())
                    .focusEffectDisabled()
            }
        }

        if connect {
            SettingsGroup(title: "Pair a Device") { pair }
                .animation(Motion.smooth.animation, value: daemon.pairing)
                .animation(Motion.smooth.animation, value: offer)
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
                    Button("Remove") { send(.relayForget(key: device.key)) }
                        .buttonStyle(QuietCapsuleButtonStyle.small)
                        .accessibilityLabel("Remove \(device.name)")
                }
            }
        }
    }

    // MARK: Pairing

    @ViewBuilder private var pair: some View {
        if let pairing = daemon.pairing {
            VStack(alignment: .leading, spacing: Space.s8) {
                Text("\(pairing.name) wants to connect")
                Text(pairing.digits.map(String.init).joined(separator: " "))
                    .font(LoomFont.title.font.monospaced().weight(.semibold))
                    .accessibilityLabel("Digits \(pairing.digits.map(String.init).joined(separator: " "))")
                Text("Accept only if it shows the same 4 digits.").loomText(.footnote)
                HStack(spacing: Space.s8) {
                    Spacer()
                    Button("Refuse") { confirm(pairing, false) }.buttonStyle(QuietCapsuleButtonStyle())
                    Button("Accept") { confirm(pairing, true) }.buttonStyle(ProminentButtonStyle()).keyboardShortcut(.defaultAction)
                }
            }
            .padding(Space.s12)
            .transition(Self.swap)
        } else if let offer {
            HStack(spacing: Space.s16) {
                code(offer.url)
                VStack(alignment: .leading, spacing: Space.s8) {
                    Text("Scan with Loom on your iPhone.")
                    Text("Both screens then show 4 digits to match.").loomText(.footnote)
                    Text("Works once, for 10 minutes.").loomText(.footnote)
                }
                Spacer(minLength: 0)
            }
            .padding(Space.s12)
            .transition(Self.swap)
            // An expired code is put away; Show Code makes a new one.
            .task(id: offer) {
                try? await Task.sleep(for: .seconds(max(0, offer.expires.timeIntervalSinceNow)))
                if self.offer == offer { self.offer = nil }
            }
        } else {
            SettingsRow(label: "New device", detail: "Shows a code to scan with Loom on your iPhone") {
                Button("Show Code") { showCode() }.buttonStyle(QuietCapsuleButtonStyle.small)
            }
            .transition(Self.swap)
        }
    }

    /// The pairing code as a QR code: black on white in either appearance, so any camera reads it.
    private func code(_ url: String) -> some View {
        Group {
            if let image = Self.qr(url) { Image(nsImage: image).interpolation(.none).resizable() } else { Color.clear }
        }
        .padding(Space.s8)
        .frame(width: 112, height: 112)
        .background(.white, in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
        .accessibilityLabel("Pairing code")
        .accessibilityHint("Scan it with Loom on your iPhone")
    }

    static func qr(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage else { return nil }
        let rep = NSCIImageRep(ciImage: out)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    private func showCode() {
        Task {
            switch await daemon.request(.relayPair(name: Host.current().localizedName)) {
            case let .relayOffer(url, expires):
                offer = Offer(url: url, expires: Date(timeIntervalSince1970: TimeInterval(expires)))
                problem = nil
            case let .error(message): problem = message
            default: problem = "Loom’s core didn’t give a code; try again." 
            }
        }
    }

    private func confirm(_ pairing: Daemon.Pairing, _ accept: Bool) {
        daemon.pairing = nil
        offer = nil  // used
        send(.relayConfirm(digits: pairing.digits, accept: accept))
    }

    private func send(_ msg: ClientMsg) {
        Task {
            if case let .error(message) = await daemon.request(msg) { problem = message } else { problem = nil }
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
        let how = "Without Tailscale, devices away from home connect through loom-relay, run on a server you host. Paste what it prints."
        guard let relay, relay.server != nil else { return how }
        guard relay.connect else { return "Used while devices are allowed to connect." }
        if relay.reached { return "Connected. Devices can reach this Mac through it." }
        if let problem = relay.problem { return "Can’t reach it: \(problem)." }
        return "Connecting…"
    }

    private func listening(_ relay: Daemon.Relay?) -> String {
        guard let relay, relay.connect else { return "" }
        guard let port = relay.port else { return "Loom couldn’t listen for devices. Another app may be using port 7347." }
        return "Listening on port \(port)."
    }

    private static func date(_ unix: UInt64) -> String {
        Date(timeIntervalSince1970: TimeInterval(unix)).formatted(date: .abbreviated, time: .omitted)
    }
}
