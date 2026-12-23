import CoreGraphics
import Foundation

/// Where the terminal offers Jump to bottom while the reader is scrolled up
/// (`devswitch.terminal.jump`, Developer > Switches > Terminal Jump to Bottom). `row` is the look
/// before: a row of its own above the keys, which took 36 pt from the page each time it showed.
/// Every other style leaves the dock's height, and so the rows, alone. A missing or unknown value
/// is `shipped`.
public enum TerminalJumpStyle: String, CaseIterable, Sendable {
    /// Its own row above the keys, taken from the page while it shows.
    case row
    /// A small round button over the rows, at the bottom trailing corner.
    case corner
    /// The key row's trailing pinned key (Customize Keys) is Jump to bottom while scrolled up.
    /// With the key row hidden (Hide Toolbar) it is the corner button.
    case key
    /// A short tab standing on the dock's top edge, over the end of the last row.
    case tab
    /// A cap at the bottom end of the scroll indicator's track.
    case scroller
    /// No button: a hard flick toward the newest rows runs all the way; a hairline on the dock's
    /// edge says the page is scrolled up.
    case flick

    public static let defaultsKey = "devswitch.terminal.jump"
    /// What a build without the switch draws (Release builds always).
    public static let shipped: TerminalJumpStyle = .corner

    /// The style stored under `defaultsKey`, or `shipped`.
    public init(stored: String?) {
        self = stored.flatMap(Self.init(rawValue:)) ?? Self.shipped
    }

    public static var current: TerminalJumpStyle {
        TerminalJumpStyle(stored: UserDefaults.standard.string(forKey: defaultsKey))
    }

    public var title: String {
        switch self {
        case .row: "Row above the keys (before)"
        case .corner: "1 · Corner button (recommended)"
        case .key: "2 · Key in the key row"
        case .tab: "3 · Tab on the dock's edge"
        case .scroller: "4 · Scroll bar end cap"
        case .flick: "5 · Flick down, no button"
        }
    }

    /// What is drawn over the rows, above the dock: nil when nothing is (`row` has its own row, and
    /// `key` sits in the key row while that shows). Nothing is drawn over a text selection: the
    /// handles and the selected text under it stay reachable.
    public func overlay(keyRowShown: Bool, selecting: Bool) -> TerminalJumpStyle? {
        guard !selecting else { return nil }
        switch self {
        case .row: return nil
        case .key: return keyRowShown ? nil : .corner
        case .corner, .tab, .scroller, .flick: return self
        }
    }

    /// The finger's speed at lift (pt/ms, positive toward the newest rows) from which a flick runs
    /// to the bottom. An ordinary scroll lifts under about 2.
    public static let flickSpeed: CGFloat = 3

    public static func flickRunsToBottom(style: TerminalJumpStyle, scrolledUp: Bool, speed: CGFloat) -> Bool {
        style == .flick && scrolledUp && speed >= flickSpeed
    }
}

/// Output that arrived below a reader: rows added since the page was scrolled up.
public struct TerminalJumpBadge: Equatable, Sendable {
    public private(set) var rows = 0

    public init() {}

    /// The document's end moved. Counts only while scrolled up, and never the older rows a replay
    /// brings in above the reader.
    public mutating func grew(by added: Int, scrolledUp: Bool, rebuilding: Bool) {
        guard scrolledUp else { return reset() }
        guard !rebuilding, added > 0 else { return }
        rows += added
    }

    public mutating func reset() { rows = 0 }

    /// Exact to 99, so a flood changes the text (and redraws the control) at most 100 times.
    public var label: String? {
        switch rows {
        case ...0: nil
        case ...99: String(rows)
        default: "99+"
        }
    }
}
