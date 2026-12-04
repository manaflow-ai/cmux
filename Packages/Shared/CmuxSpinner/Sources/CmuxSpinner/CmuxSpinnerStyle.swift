public import Foundation

/// How a cmux spinner draws and moves. Every style is one Core Animation tree that the render server
/// runs (no per-frame work in the app), keyed under ``CmuxSpinnerLayer/keyPrefix``, on the shared
/// period's clock, in one ink, at any side.
///
/// The phone picks one at runtime with the DEV switch `ui.spinner` (`devswitch.ui.spinner`, the
/// iPhone app's DevSwitches catalog) so the candidates can be compared on a device; a build without the
/// Developer page removes every stored switch at launch, so it always draws ``standard``.
public enum CmuxSpinnerStyle: String, CaseIterable, Sendable, Hashable {
    /// A thin arc over a faint track whose length breathes (the head runs ahead, the tail catches up)
    /// while the whole turns once per period: the native circular indicator, quieter.
    case arc
    /// Three dots whose ink rises and falls left to right: no turning at all.
    case dots
    /// The cmux chevron's outline, faint, with a bright stroke running round it once per period.
    case chevron
    /// Eight short spokes whose ink fades round the circle once per period: `UIActivityIndicatorView`'s look.
    case spokes
    /// The spinner before this switch: a 72% arc of one length turning once per period.
    case classic

    /// The style a spinner draws when nothing (or an unknown value) is stored. On the phone, picked
    /// from the candidates (Aziz: "prototype better spinners we can use consistently across our
    /// app"). On the Mac it stays the classic arc, which CmuxNextDesign's StatusIndicatorLayer draws
    /// for every other Mac spinner; the switch is the phone's.
    #if os(macOS)
    public static let standard: CmuxSpinnerStyle = .classic
    #else
    public static let standard: CmuxSpinnerStyle = .arc
    #endif

    /// The DEV switch's name in the iPhone app's catalog (`DevSwitches.all`).
    public static let switchName = "ui.spinner"
    /// Its `UserDefaults` key.
    public static let switchKey = "devswitch.ui.spinner"

    /// The picker label of the switch's value.
    public var title: String {
        switch self {
        case .arc: "Arc"
        case .dots: "Dots"
        case .chevron: "Chevron (cmux)"
        case .spokes: "Spokes"
        case .classic: "Classic (before)"
        }
    }

    /// The style a stored switch value names; nil or unknown is ``standard``.
    public init(switchValue: String?) {
        self = switchValue.flatMap(CmuxSpinnerStyle.init(rawValue:)) ?? .standard
    }

    /// The style in effect: the DEV switch's value in `defaults`, else ``standard``.
    public static func current(in defaults: UserDefaults = .standard) -> CmuxSpinnerStyle {
        CmuxSpinnerStyle(switchValue: defaults.string(forKey: switchKey))
    }

    /// Whether the style turns (a rotation) rather than pulsing in place.
    public var turns: Bool { self != .dots }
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

extension Notification.Name {
    /// Posted on the main thread when the `ui.spinner` switch's style changes (``CmuxSpinnerStyleCenter``).
    public static let cmuxSpinnerStyleDidChange = Notification.Name("cmux.spinner.styleDidChange")
}

/// One watcher of the `ui.spinner` switch for the whole process: it reads the switch when defaults
/// change and posts ``Foundation/Notification/Name/cmuxSpinnerStyleDidChange`` only when the style
/// itself changed, so the UIKit and AppKit spinner views (feed rows hold many) each pay one cheap
/// notification, not a defaults read per change.
@MainActor public final class CmuxSpinnerStyleCenter {
    public static let shared = CmuxSpinnerStyleCenter()

    /// The style in effect.
    public private(set) var style: CmuxSpinnerStyle
    private var token: (any NSObjectProtocol)?

    private init() {
        style = .current()
        token = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { CmuxSpinnerStyleCenter.shared.reread() }
        }
    }

    private func reread() {
        let now = CmuxSpinnerStyle.current()
        guard now != style else { return }
        style = now
        NotificationCenter.default.post(name: .cmuxSpinnerStyleDidChange, object: nil)
    }
}
