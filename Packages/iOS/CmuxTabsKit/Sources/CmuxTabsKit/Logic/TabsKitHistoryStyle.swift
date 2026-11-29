import Foundation

/// PROTOTYPE (DEBUG pickers only, never shipped on): where a web tab's page history
/// lives. In every style but `today` the top-left Back always leaves the tab (it never
/// walks the page's history), and the page's back and forward live somewhere else:
///
/// - `today`: what ships. Back walks the page's history first, then leaves; the back
///   circle splits into back | forward when there is forward history.
/// - `split`: adjacent controls. Back is a plain exit circle; a second glass capsule
///   with ← → slides out beside it while the page has history.
/// - `address`: inside the field. Small ‹ › sit inside the address capsule, beside the
///   page menu and reload, always there on a web tab (dimmed when unavailable).
/// - `dock`: thumb reach. A floating ‹ › capsule at the bottom-left corner of the page,
///   shown only while the page has history.
/// - `hold`: no new chrome. Tap Back leaves; press and hold it for the page's history
///   (a dot on the circle says there is some); the page's edge swipe still goes back.
///
/// Chosen with Settings > Developer > Tab History, the page menu's DEBUG row, or the
/// launch argument `-tabs-history-style NAME` (the `tabs-history-style` user default).
public enum TabsKitHistoryStyle: String, CaseIterable, Sendable, Identifiable {
    case today, split, address, dock, hold

    public static let defaultsKey = "tabs-history-style"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .today: "Today"
        case .split: "Split Back"
        case .address: "Address Pill"
        case .dock: "Thumb Dock"
        case .hold: "Hold Back"
        }
    }

    /// The style called `name`, or `today` for nil or an unknown name.
    public static func named(_ name: String?) -> TabsKitHistoryStyle {
        TabsKitHistoryStyle(rawValue: name?.trimmingCharacters(in: .whitespaces).lowercased() ?? "") ?? .today
    }

    /// The style this launch uses. Release builds always use `today`.
    public static func current(defaults: UserDefaults = .standard) -> TabsKitHistoryStyle {
        #if DEBUG
        named(defaults.string(forKey: defaultsKey))
        #else
        .today
        #endif
    }

    /// The next style (the page menu's DEBUG row cycles through them).
    public var next: TabsKitHistoryStyle {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    /// Top-left Back leaves the tab instead of walking the page's history.
    public var backLeaves: Bool { self != .today }
}

/// What the page-history controls of a style show for one tab. Platform neutral so the
/// rules are unit-tested (the toolbar reads them).
struct PageHistoryControls: Equatable, Sendable {
    /// The ← → capsule beside Back (`split`).
    var splitCapsule: Bool
    /// The ‹ › inside the address capsule (`address`).
    var inAddress: Bool
    /// The floating bottom-left ‹ › capsule (`dock`).
    var dock: Bool
    /// The dot on Back that says hold it for history (`hold`).
    var holdDot: Bool
    var backEnabled: Bool
    var forwardEnabled: Bool

    init(style: TabsKitHistoryStyle, hasHistory: Bool, canGoBackInPage: Bool, canGoForward: Bool, editing: Bool) {
        let any = hasHistory && (canGoBackInPage || canGoForward)
        splitCapsule = style == .split && any && !editing
        inAddress = style == .address && hasHistory
        dock = style == .dock && any && !editing
        holdDot = style == .hold && any
        backEnabled = hasHistory && canGoBackInPage
        forwardEnabled = hasHistory && canGoForward
    }

    init(style: TabsKitHistoryStyle, tab: TabsKitTab?, editing: Bool) {
        self.init(style: style, hasHistory: tab?.features.contains(.history) == true,
                  canGoBackInPage: tab?.navigation.canGoBackInPage == true,
                  canGoForward: tab?.navigation.canGoForward == true, editing: editing)
    }
}
