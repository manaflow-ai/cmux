import CoreGraphics
import Foundation

/// Ways to move between a workspace's tabs from a tab's bottom bar that are not a swipe (Aziz,
/// 2026-12-19: "other (non-swipe) ways to navigate tabs via the different kinds of bottom bars").
/// Each sits on the bottom bar's top edge, the same on every tab kind (a chat's composer, a
/// terminal's dock, a web page's address row), so the bar is one control whatever the tab draws in it:
///
/// - `dots`: a page control. Tap its leading or trailing half for the tab beside; drag along it to
///   scrub through the tabs, a tick per tab. VoiceOver adjusts it up and down.
/// - `counter`: "3 of 7". Tap for a menu of the workspace's tabs.
/// - `chevrons`: a back and a forward button at the bar's two ends, gone at the first and last tab.
/// - `scrub`: nothing drawn. Hold the bar still for a moment, then slide: a pill over the bar names
///   the tab under the finger, and letting go opens it.
///
/// A step to the tab beside slides there on the page swipe's own landing, which the next swipe or
/// step can catch (`PageSettle`); a jump further opens the tab at once, as the strip's quick slide does.
enum BarNavigator {
    enum Style: String, Sendable, CaseIterable {
        case off, dots, counter, chevrons, scrub

        /// The recommended default: the bar swipe does the stepping; a hold-and-slide reaches a far
        /// tab with no chrome on the bar (the ChatGPT-like compact bars stay as they are).
        static let defaultStyle: Style = .scrub

        init(switchValue: String) { self = Style(rawValue: switchValue) ?? .defaultStyle }
    }

    /// At most this many dots show; with more tabs the row shows a window around the active tab and
    /// its end dots shrink to say there are more (UIPageControl's own behavior).
    static let maxDots = 9
    /// Points of finger travel per tab while scrubbing along the dots, the counter or the bar.
    static let dotPitch: CGFloat = 14
    static let scrubPitch: CGFloat = 28
    /// How long the bar is held still before a `scrub` starts (longer than the page swipe's press
    /// rule, `ContentPaging.pressHold`, so a slow swipe never becomes a scrub).
    static let holdDuration: TimeInterval = 0.4

    /// The dots shown for `count` tabs with `active` in the middle where it can be.
    static func dotWindow(count: Int, active: Int, maxDots: Int = maxDots) -> Range<Int> {
        guard count > maxDots else { return 0..<max(0, count) }
        let clamped = min(max(0, active), count - 1)
        let start = min(max(0, clamped - maxDots / 2), count - maxDots)
        return start..<(start + maxDots)
    }

    /// A dot's scale: 1, or smaller at a window end with more tabs beyond it.
    static func dotScale(index: Int, window: Range<Int>, count: Int) -> CGFloat {
        guard !window.isEmpty else { return 1 }
        if index == window.lowerBound, window.lowerBound > 0 { return 0.5 }
        if index == window.lowerBound + 1, window.lowerBound > 0 { return 0.75 }
        if index == window.upperBound - 1, window.upperBound < count { return 0.5 }
        if index == window.upperBound - 2, window.upperBound < count { return 0.75 }
        return 1
    }

    /// The tab a scrub that started on `start` reaches after `translation` points (positive toward
    /// the trailing edge, the next tab in a left-to-right layout), `pitch` points a tab, held to
    /// the first and the last tab.
    static func scrubIndex(start: Int, translation: CGFloat, pitch: CGFloat, count: Int, rightToLeft: Bool = false) -> Int {
        guard count > 0, pitch > 0 else { return 0 }
        let steps = Int((translation / pitch).rounded(.towardZero))
        return min(count - 1, max(0, start + (rightToLeft ? -steps : steps)))
    }

    /// The tab a tap at `x` on a control `width` wide steps to: the leading half the previous tab,
    /// the trailing half the next (UIPageControl's tap), nil past either end.
    static func tapStep(x: CGFloat, width: CGFloat, active: Int, count: Int, rightToLeft: Bool = false) -> Int? {
        guard width > 0 else { return nil }
        let trailing = (x > width / 2) != rightToLeft
        return step(from: active, by: trailing ? 1 : -1, count: count)
    }

    /// The tab `by` tabs from `from`, nil past either end.
    static func step(from: Int, by: Int, count: Int) -> Int? {
        let next = from + by
        return (0..<count).contains(next) ? next : nil
    }

    /// Where the next step goes while a landing runs: one past the tab it heads to, so each of
    /// several quick taps moves one tab (as each of several quick swipes does).
    static func chainedStep(heading: Int?, active: Int, by: Int, count: Int) -> Int? {
        step(from: heading ?? active, by: by, count: count)
    }

    /// The counter's words: "3 of 7".
    static func counterText(active: Int, count: Int) -> String {
        String(localized: "\(active + 1) of \(count)", comment: "The bottom bar's tab counter: the tab on screen and how many there are")
    }
}
