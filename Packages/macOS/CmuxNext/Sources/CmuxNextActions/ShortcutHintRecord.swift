public import Foundation

/// The key after the act (CMUX-2255): a person who runs an action that has a shortcut from a menu, a button or
/// the palette is shown the key, at most ``timesPerAction`` times per action and at most one hint every
/// ``minimumGap``, and never again for an action once they pressed its key. The App shows it as a toast while
/// Show Feature Tips is on.
///
/// Client view state on this Mac (the app's defaults, as ``FeatureTipBudget``), never cmux.json.
public struct ShortcutHintRecord {
    /// The most times one action's key is shown.
    public static let timesPerAction = 3
    /// The shortest time between two hints, whichever actions.
    public static let minimumGap: TimeInterval = 300
    static let shownKey = "shortcutHints.shown"
    static let lastShownKey = "shortcutHints.lastShownAt"
    /// The count an action gets once its key was pressed: past every limit.
    static let learned = -1

    private let defaults: UserDefaults

    /// The record kept in `defaults` (a test's own suite).
    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private var shown: [String: Int] { defaults.dictionary(forKey: Self.shownKey) as? [String: Int] ?? [:] }

    /// Whether `id`'s key may show at `date`.
    public func mayShow(_ id: ActionID, at date: Date) -> Bool {
        let count = shown[id.rawValue] ?? 0
        guard count != Self.learned, count < Self.timesPerAction else { return false }
        guard let last = defaults.object(forKey: Self.lastShownKey) as? Date else { return true }
        return date.timeIntervalSince(last) >= Self.minimumGap
    }

    /// `id`'s key showed at `date`.
    public func didShow(_ id: ActionID, at date: Date) {
        var counts = shown
        counts[id.rawValue] = (counts[id.rawValue] ?? 0) + 1
        defaults.set(counts, forKey: Self.shownKey)
        defaults.set(date, forKey: Self.lastShownKey)
    }

    /// The person pressed `id`'s key: its key is never shown again.
    public func learned(_ id: ActionID) {
        var counts = shown
        guard counts[id.rawValue] != Self.learned else { return }
        counts[id.rawValue] = Self.learned
        defaults.set(counts, forKey: Self.shownKey)
    }
}
