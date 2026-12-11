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

    #if DEBUG
    /// The bench's record of the switches a launch runs with, as the app reads them: the trial's gauge
    /// (one bit a fix in `ZeroTrial.fixes`' order; 0 is today's behavior) and every `devswitch.`
    /// key stored in the app's own defaults, with its value.
    static func benchRecord() -> [String: Any] {
        let domain = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) } ?? [:]
        let stored = domain.filter { $0.key.hasPrefix("devswitch.") }
        return ["zeroFixes": ZeroTrial.fixesOn(),
                "stored": stored.map { "\($0.key.dropFirst("devswitch.".count))=\($0.value)" }.sorted()]
    }
    #endif
}
#endif
