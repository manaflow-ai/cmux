import AppKit
import CmuxNextActions
import CmuxNextDesign
import Foundation

/// The key after the act (CMUX-2255, ``ShortcutHintRecord``): after a person's run of an action that has a key,
/// from a menu, a native button or the palette, a short toast says the key. A click in a web page (its message
/// comes after the click's dispatch) and a run inside another action's run show none. Pressing the key ends the hints for that
/// action for good; the toast's Don't Show Again ends them all.
@MainActor
enum ShortcutHints {
    /// The toast's id and kind: one hint shows at a time, and Don't Show Again hides every hint.
    static let kind = "shortcutHint"

    /// Follows the person's runs in `registry` while `enabled` (Show Feature Tips) says so.
    static func install(in registry: ActionRegistry, enabled: @escaping @MainActor () -> Bool, window: @escaping @MainActor () -> NSWindow?,
                        center: CmuxToastCenter, record: ShortcutHintRecord = ShortcutHintRecord()) {
        registry.onPersonRun = { [weak registry] id, byItsKey in
            if byItsKey { return record.learned(id) }
            let now = Date()
            guard enabled(), let registry, let keys = registry.shortcutDisplay(for: id), record.mayShow(id, at: now),
                  let window = window() else { return }
            record.didShow(id, at: now)
            center.show(CmuxToast(id: kind, message: message(keys), duration: .seconds(4), cause: .person), in: window)
        }
    }

    /// The toast's words for `keys` (`⇧⌘T`).
    static func message(_ keys: String) -> String {
        String(format: String(localized: "notifications.shortcutHint", defaultValue: "Next time, press %@", bundle: .localizedModule), keys)
    }
}
