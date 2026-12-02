import Foundation

/// The words of the engine chats' native actions and notifications (`EngineChats.xcstrings`).
nonisolated enum EngineChatStrings {
    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "EngineChats", bundle: .module.inAppLanguage)
    }

    static var untitledChat: String { text("engineChats.untitledChat", "Agent chat") }
    static var waitsOnApproval: String { text("engineChats.waitsOnApproval", "Waiting for your approval") }
    static var waitsOnAnswer: String { text("engineChats.waitsOnAnswer", "Waiting for your answer") }
    static var finished: String { text("engineChats.finished", "Finished") }
    static var failedPlain: String { text("engineChats.failedPlain", "The turn failed") }
    static func failed(_ error: String) -> String {
        String(format: text("engineChats.failed", "The turn failed: %@"), String(error.prefix(240)))
    }

    /// An approval banner's body: what the agent asks to do.
    static func approvalSummary(kind: String) -> String {
        switch kind {
        case "command": text("engineChats.approval.command", "The agent wants to run a command")
        case "file-change": text("engineChats.approval.fileChange", "The agent wants to change files")
        case "file-read": text("engineChats.approval.fileRead", "The agent wants to read files")
        default: text("engineChats.approval.other", "The agent wants to use a tool")
        }
    }

    static var notAChat: String { text("engineChats.notAChat", "This is not an agent chat of this Mac.") }
    static var noEngine: String { text("engineChats.noEngine", "The agent engine is not running.") }
    static func failedAction(_ error: String) -> String {
        String(format: text("engineChats.actionFailed", "The agent engine refused: %@"), String(error.prefix(300)))
    }

    static var pageNeedsWindow: String {
        text("engineChats.pageNeedsWindow", "Open this from the cmux window: it shows the agent engine's page, in Settings > Providers or Usage.")
    }

    static var mute: String { text("engineChats.mute", "Mute Chat Notifications") }
    static var unmute: String { text("engineChats.unmute", "Unmute Chat Notifications") }
    static var pin: String { text("engineChats.pin", "Pin Chat") }
    static var unpin: String { text("engineChats.unpin", "Unpin Chat") }

    static var noMachine: String { text("engineChats.move.noMachine", "No other machine can take this chat. Add one in the chat's Settings > Connections.") }
    static func chooseMachine(_ names: [String]) -> String {
        String(format: text("engineChats.move.choose", "Name the machine to move this chat to: %@"), names.joined(separator: ", "))
    }
    static func unknownMachine(_ name: String, _ names: [String]) -> String {
        String(format: text("engineChats.move.unknown", "No machine named %1$@; choose from: %2$@"), name, names.joined(separator: ", "))
    }
    static func machineRefused(_ name: String, _ reason: String) -> String {
        String(format: text("engineChats.move.refused", "%1$@ cannot take this chat: %2$@"), name, reason)
    }
}
