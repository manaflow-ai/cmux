import Foundation

/// Reasons the File menu's Computer Use actions give. Keys live in
/// Resources/MiscHandlers.xcstrings (en, ja).
enum ComputerUseSessionStrings {
    static var noLiveSession: String {
        String(localized: "handlers.computerUse.noLiveSession", defaultValue: "No Computer Use session is running.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    static var noTarget: String {
        String(localized: "handlers.computerUse.noTarget", defaultValue: "The Computer Use session has not used an app yet, or that app quit.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    /// Show Window on an agent chat's session whose chat is gone (closed, or on no window).
    static var noCallingChat: String {
        String(localized: "handlers.computerUse.noCallingChat",
               defaultValue: "cmux cannot find the chat session that started this Computer Use session.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    /// The same for a terminal agent's session whose terminal is gone.
    static var noCallingTerminal: String {
        String(localized: "handlers.computerUse.noCallingTerminal",
               defaultValue: "cmux cannot find the terminal that started this Computer Use session.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    static var off: String {
        String(localized: "handlers.computerUse.off", defaultValue: "Computer Use is off. Turn it on in Settings > Agents > Computer Use.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    static var disabledByPolicy: String {
        String(localized: "handlers.computerUse.disabledByPolicy", defaultValue: "Your organization turned Computer Use off.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    static var helperNotRunning: String {
        String(localized: "handlers.computerUse.helperNotRunning", defaultValue: "The Computer Use helper is not running.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    static var hostUnreachable: String {
        String(localized: "handlers.computerUse.hostUnreachable", defaultValue: "The Computer Use helper did not answer.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    /// The helper refused the request; `message` is its error code.
    static func hostRefused(_ message: String) -> String {
        String(format: String(localized: "handlers.computerUse.hostRefused", defaultValue: "The Computer Use helper refused: %@",
                              table: "MiscHandlers", bundle: .module.inAppLanguage), message)
    }

    static var noApp: String {
        String(localized: "handlers.computerUse.noApp", defaultValue: "Name the app (app_id).", table: "MiscHandlers", bundle: .module.inAppLanguage)
    }
    static var noDecision: String {
        String(localized: "handlers.computerUse.noDecision", defaultValue: "The decision must be always or never.",
               table: "MiscHandlers", bundle: .module.inAppLanguage)
    }

    /// Why no helper answers, from the phase `computer_use.status` reports.
    static func notRunning(_ phase: ComputerUseSetup.Phase) -> String {
        switch phase {
        case .off: off
        case .disabledByPolicy: disabledByPolicy
        case .unavailable, .starting, .failed, .ready, .versionMismatch: helperNotRunning
        }
    }
}
