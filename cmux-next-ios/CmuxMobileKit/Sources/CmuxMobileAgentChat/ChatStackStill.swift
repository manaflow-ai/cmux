#if os(iOS)
import CmuxMobileModel
import Foundation

/// Whether a chat's rows stand still while its composer takes its place (`devswitch.chat.stackStill`).
///
/// A chat opens with no turns and the composer drawn whole (93 pt); its history then brings the
/// first turns and the composer collapses to its capsule (46 pt). That is meant to happen at once.
/// `off` (the default, as it has been) decides it from the store's newest change when the
/// composer's view updates. An event the store took in between (the history's `historyLoading`: 3
/// of 16 launches of a slot's UI test simulator, 2026-12-12) made the composer collapse on its
/// spring: a chat on its newest row rode the stack down 47 pt in 5 to 12 steps over about 0.6 s,
/// and a step that landed between the list's reload and its layout pass placed the rows against
/// the content's height before the reload (4,064 for 6,511 pt: 2,449 pt off in one frame, risen
/// back over 12). `on` decides it from how the first turns came, and a step of the stack's height
/// takes the list's content height first. A bench's launch environment says it with
/// `CMUX_MOBILE_CHAT_STACKSTILL`.
enum ChatStackStill {
    static let switchName = "chat.stackStill"

    static var isOn: Bool {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_STACKSTILL"] { return asked == "on" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key(switchName)) == "on"
    }
}
#endif
