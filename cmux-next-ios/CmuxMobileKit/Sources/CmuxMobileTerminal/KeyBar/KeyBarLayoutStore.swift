#if os(iOS)
import Foundation
import Observation

/// The key row's keys, as the person arranged them on this phone
/// (Customize Keys). Kept in this device's `UserDefaults`, which nothing
/// syncs: another phone keeps its own row. Every terminal's row reads the
/// one shared store, so a change shows in all of them at once.
@Observable @MainActor
final class KeyBarLayoutStore {
    static let shared = KeyBarLayoutStore(defaults: .standard)

    /// The stored row's key.
    static let defaultsKey = "terminal.keyBar.layout"

    private let defaults: UserDefaults
    private(set) var layout: KeyBarLayout

    init(defaults: UserDefaults) {
        self.defaults = defaults
        // DEBUG UI tests start from the standard row (`-cmux-mobile-keybar-reset`).
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-keybar-reset") {
            defaults.removeObject(forKey: Self.defaultsKey)
        }
        #endif
        layout = KeyBarLayout.decoded(defaults.data(forKey: Self.defaultsKey))
        // DEBUG pair-e2e's terminal leg taps Ctrl-C by its identifier (`-cmux-mobile-terminal-e2e`): the
        // row starts with it, where a tap reaches it without scrolling the row. Not stored.
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-cmux-mobile-terminal-e2e") {
            layout = Self.interruptFirst(layout)
        }
        #endif
    }

    #if DEBUG
    /// `layout` with Ctrl-C as its first key.
    nonisolated static func interruptFirst(_ layout: KeyBarLayout) -> KeyBarLayout {
        KeyBarLayout(keys: [.chord("c")] + layout.keys.filter { $0 != .chord("c") })
    }
    #endif

    func update(_ change: (inout KeyBarLayout) -> Void) {
        var next = layout
        change(&next)
        guard next != layout else { return }
        layout = next
        if next.isStandard {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(next.encoded(), forKey: Self.defaultsKey)
        }
    }

    /// Reset to Default: the standard row, and nothing stored.
    func reset() {
        layout = .standard
        defaults.removeObject(forKey: Self.defaultsKey)
    }
}
#endif
