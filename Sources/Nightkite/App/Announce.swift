// SPDX-License-Identifier: Apache-2.0
import SwiftUI

/// Has VoiceOver say something the screen only shows: an agent asking, finishing or failing, a list's highlighted row.
/// Nothing happens without VoiceOver. `urgent` cuts in on what's being read.
@MainActor func announce(_ words: String, urgent: Bool = false) {
    var a = AttributedString(words)
    a.accessibilitySpeechAnnouncementPriority = urgent ? .high : .default
    AccessibilityNotification.Announcement(a).post()
}
