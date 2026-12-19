// SPDX-License-Identifier: Apache-2.0
import AppKit
import Shuttle
import UserNotifications

/// Tells you when an agent needs you and you're not looking at it: a notification (click it to go there) and a
/// count on the Dock icon.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private var asked = false

    func start() { UNUserNotificationCenter.current().delegate = self }

    /// A session's state changed from `old`.
    func changed(_ s: Session, from old: SessionState?) {
        if old == .needsYou, s.state != .needsYou {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [s.id])  // answered
        }
        guard s.state == .needsYou, old != .needsYou, !(NSApp.isActive && Workspace.shared.selected == s.id) else { return }
        let content = UNMutableNotificationContent()
        content.title = s.title
        content.body = s.detail.isEmpty ? "\(s.agentName) needs you" : s.detail
        content.sound = .default
        content.userInfo = ["session": s.id]
        let center = UNUserNotificationCenter.current()
        Task {
            if !asked {
                asked = true
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            }
            try? await center.add(UNNotificationRequest(identifier: s.id, content: content, trigger: nil))
        }
    }

    /// The Dock shows how many agents are waiting on you.
    func badge(_ sessions: [Session]) {
        let waiting = sessions.count { $0.state == .needsYou && !$0.archived }
        NSApp.dockTile.badgeLabel = waiting > 0 ? "\(waiting)" : nil
    }

    /// Clicking a notification opens its session.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = response.notification.request.content.userInfo["session"] as? String else { return }
        await MainActor.run {
            Workspace.shared.open(id)
            NSApp.activate()
        }
    }

    /// While Nightkite is in front, only sessions you aren't looking at show a banner.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let id = notification.request.content.userInfo["session"] as? String
        return await MainActor.run { id == Workspace.shared.selected ? [] : [.banner, .sound] }
    }
}
