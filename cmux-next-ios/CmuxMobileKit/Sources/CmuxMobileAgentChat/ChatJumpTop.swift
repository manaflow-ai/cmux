#if os(iOS)
import CmuxMobileModel
import Foundation

/// Which way Jump to top reaches the chat's first turn (`devswitch.chat.jumpTop`).
///
/// `pages` is how it has always gone: the list scrolls to its first row and goes on through each
/// older page. `swap` reads the chat's first page ahead and keeps it, and the jump is one bounded
/// motion onto it. Only developer builds have the switch (release builds remove every stored
/// switch at launch) and only cmux INTERNAL has the Settings > Internal choice, so every other
/// build is always on `pages`. A bench's launch environment says it with `CMUX_MOBILE_CHAT_JUMPTOP`.
enum ChatJumpTop {
    static let switchName = "chat.jumpTop"

    static var swaps: Bool {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_JUMPTOP"] { return asked == "swap" }
        #endif
        // A developer switch, where a build has one, wins; else cmux INTERNAL's choice in Settings > Internal.
        if let set = UserDefaults.standard.string(forKey: DevSwitches.key(switchName)) { return set == "swap" }
        return InternalSettings.chatJumpTop() == "swap"
    }
}
#endif
