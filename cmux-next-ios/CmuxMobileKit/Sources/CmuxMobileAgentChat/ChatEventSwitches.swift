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

    /// `devswitch.chat.pressureSpill` is `sides` (`CMUX_MOBILE_CHAT_PRESSURE_SPILL` says it for one
    /// launch). Read at each memory warning.
    static var pressureSpillsBySide: Bool {
        #if DEBUG
        if let bench = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_PRESSURE_SPILL"] { return bench == "sides" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.pressureSpill")) == "sides"
    }

    #if DEBUG
    /// The bench's record of the switches a launch runs with, as the app reads them: the trial's gauge
    /// (one bit a fix in `ZeroTrial.fixes`' order; 0 is today's behavior) and every `devswitch.`
    /// key the app's defaults answer, with its value. Not the app's own domain alone: a simulator's
    /// `defaults write` lands outside the app's container, and the switches read it all the same.
    static func benchRecord() -> [String: Any] {
        let stored = UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasPrefix("devswitch.") }
        return ["zeroFixes": ZeroTrial.fixesOn(),
                "stored": stored.map { "\($0.key.dropFirst("devswitch.".count))=\($0.value)" }.sorted()]
    }
    #endif
}
#endif
