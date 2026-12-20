// SPDX-License-Identifier: Apache-2.0
import AppKit
import CoreImage.CIFilterBuiltins
import NightKit
import Shuttle
import SwiftUI

/// The iPhone app isn't on the App Store yet: until it is, Relay shows greyed out with this note. Flip to ship.
enum Phone {
    static let released = false
    static let note = "The iPhone app isn’t released yet. Relay turns on when it is."
}

/// Pairing a device: Show Code, its QR code while it lasts, then the 4 digits to compare. In Settings → Relay and in
/// the sidebar's Relay popover.
struct RelayPairing: View {
    let daemon: Daemon
    @Binding var problem: String?
    @State private var offer: Offer?

    struct Offer: Equatable { let url: String, expires: Date }
    /// What shows next fades in; what it showed goes at once, so the two never overlap while it changes height.
    private static let swap = AnyTransition.asymmetric(insertion: .opacity, removal: .identity)

    var body: some View {
        Group {
            if let pairing = daemon.pairing {
                VStack(alignment: .leading, spacing: Space.s8) {
                    Text("\(pairing.name) wants to connect")
                    Text(pairing.digits.map(String.init).joined(separator: " "))
                        .font(NightFont.title.font.monospaced().weight(.semibold))
                        .accessibilityLabel("Digits \(pairing.digits.map(String.init).joined(separator: " "))")
                    Text("Accept only if it shows the same 4 digits.").nightText(.footnote)
                    HStack(spacing: Space.s8) {
                        Spacer()
                        Button("Refuse") { confirm(pairing, false) }.quietButton()
                        Button("Accept") { confirm(pairing, true) }.prominentButton().keyboardShortcut(.defaultAction)
                    }
                }
                .padding(Space.s12)
                .transition(Self.swap)
            } else if let offer {
                HStack(spacing: Space.s16) {
                    Self.code(offer.url)
                    VStack(alignment: .leading, spacing: Space.s8) {
                        Text("Scan with Nightkite on your iPhone.")
                        Text("Both screens then show 4 digits to match.").nightText(.footnote)
                        Text("Works once, for 10 minutes.").nightText(.footnote)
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
                SettingsRow(label: "New device", detail: "Shows a code to scan with Nightkite on your iPhone") {
                    Button("Show Code") { showCode() }.quietButton(small: true)
                }
                .transition(Self.swap)
            }
        }
        .animation(Motion.smooth.animation, value: daemon.pairing)
        .animation(Motion.smooth.animation, value: offer)
        .onChange(of: daemon.pairing) { _, now in
            if let now { AccessibilityNotification.Announcement("\(now.name) wants to connect").post() }
        }
        // Relay went off (here, or by a restart of Nightkite's core): its code is gone.
        .onChange(of: daemon.relay?.connect) { if daemon.relay?.connect != true { offer = nil } }
    }

    /// The pairing code as a QR code: black on white in either appearance, so any camera reads it.
    static func code(_ url: String) -> some View {
        Group {
            if let image = qr(url) { Image(nsImage: image).interpolation(.none).resizable() } else { Color.clear }
        }
        .padding(Space.s8)
        .frame(width: 112, height: 112)
        .background(.white, in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
        .accessibilityLabel("Pairing code")
        .accessibilityHint("Scan it with Nightkite on your iPhone")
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
            default: problem = "Nightkite’s core didn’t give a code; try again."
            }
        }
    }

    private func confirm(_ pairing: Daemon.Pairing, _ accept: Bool) {
        daemon.pairing = nil
        offer = nil  // used
        Task {
            if case let .error(message) = await daemon.request(.relayConfirm(digits: pairing.digits, accept: accept)) { problem = message }
        }
    }
}
