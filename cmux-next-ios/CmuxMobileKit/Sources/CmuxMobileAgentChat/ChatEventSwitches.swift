#if os(iOS)
import CmuxMobileModel
import Foundation

/// The developer switches of the events lane (2026-12-11), read where the chat needs them.
enum ChatEventSwitches {
    /// `devswitch.chat.foldLand` is `rise` (`CMUX_MOBILE_CHAT_FOLD_LAND` says it for one launch).
    /// Read once a launch: the follow asks on every frame it places.
    static let foldRises: Bool = {
        #if DEBUG
        if let bench = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_FOLD_LAND"] { return bench == "rise" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.foldLand")) == "rise"
    }()

    /// `devswitch.chat.findClose` is `resign` (`CMUX_MOBILE_CHAT_FIND_CLOSE` says it for one launch).
    /// Read at each Done.
    static var findResignsFirst: Bool {
        #if DEBUG
        if let bench = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_FIND_CLOSE"] { return bench == "resign" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.findClose")) == "resign"
    }
}
#endif
