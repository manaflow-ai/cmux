import CmuxDomain
import SwiftUI

// What the sign-in sheet needs that is not a look: its countdown's schedule, an error's one
// line, and where a DEBUG launch starts. Its buttons, field, code boxes and shake are the design
// system's.

/// Where a DEBUG launch starts the signed-out screens, so a UI test or a screenshot can begin on
/// the email sheet. Always the welcome alone in a release build.
enum SessionLaunchArguments {
    /// `-cmux-email YES` opens the email sheet over the welcome at launch.
    static var opensEmailSheet: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: "cmux-email")
        #else
        false
        #endif
    }

    /// `-cmux-email-code ADDRESS` (with `-cmux-email YES`) starts the sheet on its code step, as
    /// if a code had been sent to that address.
    static var codeStepAddress: String? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "cmux-email-code")
        #else
        nil
        #endif
    }
}

/// Once a second from `from`, stopping after the first tick at or past `until`: a countdown
/// ("Resend in 0:12") whose text no longer changes once it reaches its end ("Resend code") draws
/// that text once, not every second.
struct CountdownSchedule: TimelineSchedule, Sendable {
    let from: Date
    let until: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(ticks: PeriodicTimelineSchedule(from: from, by: 1).entries(from: startDate, mode: mode), until: until)
    }

    struct Entries: Sequence, IteratorProtocol {
        var ticks: PeriodicTimelineSchedule.Entries
        let until: Date
        var ended = false

        mutating func next() -> Date? {
            guard !ended, let date = ticks.next() else { return nil }
            if date >= until { ended = true }
            return date
        }
    }
}

extension UserFacingError {
    /// The error as the one line an inline message shows: what happened, then what to do.
    var line: String {
        guard let message, !message.isEmpty else { return title }
        // A message that already says what happened stands alone.
        if message.hasPrefix(title) { return message }
        let ended = title.last.map { ".!?".contains($0) } ?? false
        return ended ? "\(title) \(message)" : "\(title). \(message)"
    }
}
