public import Foundation

/// How a cmux spinner draws and moves. Every style is one Core Animation tree that the render server
/// runs (no per-frame work in the app), keyed under ``CmuxSpinnerLayer/keyPrefix``, on the shared
/// period's clock, in one ink, at any side.
///
/// Which style a spinner draws depends on its ``CmuxSpinnerRole`` (what it waits for): each role has its
/// own style, and the phone can pick another per role with the DEV switches `ui.spinner.<role>`, or one
/// for every role with `ui.spinner` (the iPhone app's DevSwitches catalog). A build without the
/// Developer page removes every stored switch at launch, so it always draws each role's ``CmuxSpinnerRole/standard``.
public enum CmuxSpinnerStyle: String, CaseIterable, Sendable, Hashable {
    /// Eight short spokes, the head darkest, stepping round once a second: `UIActivityIndicatorView`'s
    /// look, and the refresh wheel's.
    case spokes
    /// Three dots whose ink rises and falls left to right: no turning at all.
    case dots
    /// The cmux chevron's outline, faint, with a bright stroke running round it once per period.
    case chevron
    /// The spinner before the roles: a 72% arc of one length turning once per period.
    case classic

    /// The style a layer draws before its host picks one. On the Mac every role is the classic arc,
    /// which CmuxNextDesign's StatusIndicatorLayer draws for every other Mac spinner.
    #if os(macOS)
    public static let standard: CmuxSpinnerStyle = .classic
    #else
    public static let standard: CmuxSpinnerStyle = .spokes
    #endif

    /// The DEV switch that sets one style for every role (`auto`: each role's own).
    public static let switchName = "ui.spinner"
    /// Its `UserDefaults` key.
    public static let switchKey = "devswitch.ui.spinner"
    /// The `ui.spinner` value that leaves each role to its own switch.
    public static let automatic = "auto"

    /// The picker label of the switch's value.
    public var title: String {
        switch self {
        case .spokes: "Spokes"
        case .dots: "Dots"
        case .chevron: "Chevron (cmux)"
        case .classic: "Classic (before)"
        }
    }

    /// The style a role draws: `ui.spinner`'s style when it names one, else the role's own switch's,
    /// else the role's standard. Nil, `auto` or an unknown value falls through, so a value an earlier
    /// build stored for a style that is gone (`arc`, removed 2026-12-04) draws the role's standard.
    public static func resolve(role: CmuxSpinnerRole, everywhere: String?, roleValue: String?) -> CmuxSpinnerStyle {
        everywhere.flatMap(CmuxSpinnerStyle.init(rawValue:))
            ?? roleValue.flatMap(CmuxSpinnerStyle.init(rawValue:))
            ?? role.standard
    }

    /// The style in effect for `role`, read from `defaults` (the DEV switches).
    public static func current(for role: CmuxSpinnerRole, in defaults: UserDefaults = .standard) -> CmuxSpinnerStyle {
        resolve(role: role, everywhere: defaults.string(forKey: switchKey), roleValue: defaults.string(forKey: role.switchKey))
    }

    /// Whether the style turns (a rotation) rather than pulsing in place.
    public var turns: Bool { self != .dots && self != .chevron }
}

/// What a spinner waits for. Each role has one style (``standard``), picked from what Apple's own apps
/// draw in the same place, so a person reads the same wait the same way everywhere in the app.
public enum CmuxSpinnerRole: String, CaseIterable, Sendable, Hashable {
    /// A screen, sheet or section with nothing to show until it loads (its one loading state).
    case page
    /// Beside words: a row's trailing state, a status line, a toast, a list's paging footer.
    case inline
    /// In place of a button's label or icon while its action runs; keeps the button's size.
    case button
    /// An agent or the Chief at work in a conversation: thinking, typing, running a tool.
    case thinking
    /// Reaching the Mac or a machine: attaching a terminal, connecting a workspace, reconnecting.
    case connecting

    /// The role's style. On the phone, spokes everywhere but an agent at work (Aziz, 2026-12-04, of
    /// the I32 placements: the arc is "too heavy"; spokes and dots stay):
    /// - page, inline, button and connecting: spokes. Mail, App Store, Settings and Files show the
    ///   system's spoked indicator for a screen loading and beside a row's words ("Checking for
    ///   Update…"); SwiftUI's `ProgressView()` is the same on iOS, and a `UIButton` whose
    ///   configuration `showsActivityIndicator` draws it in place of its label.
    /// - thinking: dots. Messages' typing bubble; the Chief's own typing dots are the same family.
    ///
    /// On the Mac every role is the classic arc (CmuxNextDesign's StatusIndicatorLayer).
    public var standard: CmuxSpinnerStyle {
        #if os(macOS)
        .classic
        #else
        switch self {
        case .page, .inline, .button, .connecting: .spokes
        case .thinking: .dots
        }
        #endif
    }

    /// Its DEV switch's name in the iPhone app's catalog (`DevSwitches.all`).
    public var switchName: String { "ui.spinner.\(rawValue)" }
    /// Its `UserDefaults` key.
    public var switchKey: String { "devswitch.\(switchName)" }

    /// The role's name, for the switches page and the lab.
    public var title: String {
        switch self {
        case .page: "Page loading"
        case .inline: "Inline"
        case .button: "Button"
        case .thinking: "Agent thinking"
        case .connecting: "Connecting"
        }
    }
}

/// The three sides of the spinner scale; every spinner in the app is one of them, or a control size
/// that maps to one (`CmuxSpinner.side(for:)`).
public enum CmuxSpinnerScale: Sendable, Hashable, CaseIterable {
    /// Beside a line of text: a row's trailing state, a button's label, a status line (14 pt).
    case inline
    /// On its own in a small space: a list's footer, a sheet's state, a field (20 pt).
    case small
    /// The one thing a page shows while it loads (28 pt).
    case large

    /// The side in points.
    public var side: Double {
        switch self {
        case .inline: 14
        case .small: 20
        case .large: 28
        }
    }

    /// Its name, for the lab.
    public var title: String {
        switch self {
        case .inline: "Inline"
        case .small: "Small"
        case .large: "Large"
        }
    }
}
