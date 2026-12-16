#if os(iOS)
import CmuxMobileModel
import Foundation

/// Whether a chat's rows stand still while its composer takes its place (`devswitch.chat.stackStill`).
///
/// A chat opens with no turns and the composer drawn whole (93 pt); its history then brings the
/// first turns and the composer collapses to its capsule (46 pt). That is meant to happen at once.
/// `off` (the default until 2026-12-16) decided it from the store's newest change when the
/// composer's view updated. An event the store took in between (the history's `historyLoading`: 3
/// of 16 launches of a slot's UI test simulator, 2026-12-12) made the composer collapse on its
/// spring: a chat on its newest row rode the stack down 47 pt in 5 to 12 steps over about 0.6 s,
/// and a step that landed between the list's reload and its layout pass placed the rows against
/// the content's height before the reload (4,064 for 6,511 pt: 2,449 pt off in one frame, risen
/// back over 12). That ride was the chat scroll bench's cold-open shift: `openShiftPt` 47 on both
/// cold opens of a run, its rows moved after they first stood (2026-12-16).
///
/// `on`, the default, decides it from how the first turns came (`composerOpensOnHistory`), and a
/// step of the stack's height takes the list's content height first. `off` keeps the old way, for
/// comparing. A bench's launch environment says it with `CMUX_MOBILE_CHAT_STACKSTILL`.
enum ChatStackStill {
    static let switchName = "chat.stackStill"

    static var isOn: Bool {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_STACKSTILL"] { return asked != "off" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key(switchName)) != "off"
    }

    /// Whether the composer of a chat that opens is placed collapsed at once: its first turns came
    /// as its history. Read a view update after they came, so not from the store's newest change,
    /// which the next event (the history's own `historyLoading`) ends.
    @MainActor
    static func composerOpensOnHistory(_ store: AgentChatStore) -> Bool {
        isOn ? store.openedOnHistory : store.lastChangeWasReplay
    }
}
#endif
