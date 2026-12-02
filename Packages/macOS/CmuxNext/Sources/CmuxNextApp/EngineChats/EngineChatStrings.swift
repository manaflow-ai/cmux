import CmuxNextEngine
import CmuxNextErrorJournal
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
        case "mcp-elicitation": text("engineChats.approval.elicitation", "A tool asks for your input")
        default: text("engineChats.approval.other", "The agent wants to use a tool")
        }
    }

    /// The characters of the agent's own prompt a banner shows at most.
    static let promptLimit = 400

    /// An approval banner's body: what the agent asks (the request kind), its own words (the
    /// command, or the files and the tool) with secrets redacted, the tool's app, why it asks, and
    /// what Always allow covers.
    static func approvalBody(_ detail: EngineApprovalDetail) -> String {
        var lines = [approvalSummary(kind: detail.kind)]
        if let prompt = detail.prompt.map(shownPrompt), !prompt.isEmpty { lines.append(prompt) }
        if let app = detail.appName { lines.append(String(format: text("engineChats.approval.tool", "Tool: %@"), app)) }
        if let reason = detail.reason.map(shownPrompt), !reason.isEmpty { lines.append(reason) }
        switch detail.alwaysDecision {
        case "acceptAlways":
            lines.append(detail.alwaysLabel.map { String(format: text("engineChats.approval.alwaysNamed", "Always allow: %@"), $0) }
                ?? text("engineChats.approval.always", "Always allow keeps allowing this from now on."))
        case "acceptForSession":
            lines.append(text("engineChats.approval.alwaysSession", "Always allow covers this chat's session only."))
        default:
            break
        }
        return lines.joined(separator: "\n")
    }

    /// The agent's text with secrets redacted, on one line, cut to ``promptLimit``.
    static func shownPrompt(_ text: String) -> String {
        let redacted = ErrorRedactor().redact(String(text.prefix(promptLimit * 4)))
        let oneLine = redacted.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return oneLine.count > promptLimit ? String(oneLine.prefix(promptLimit)) + "…" : oneLine
    }

    static var notAChat: String { text("engineChats.notAChat", "This is not an agent chat of this Mac.") }
    static var noEngine: String { text("engineChats.noEngine", "The agent engine is not running.") }
    static func failedAction(_ error: String) -> String {
        String(format: text("engineChats.actionFailed", "The agent engine refused: %@"), String(error.prefix(300)))
    }

    static var pageNeedsWindow: String {
        text("engineChats.pageNeedsWindow", "Open this from the cmux window: it shows the agent engine's page, in Settings > Providers or Usage.")
    }

    static var installOnProvidersPage: String {
        text("engineChats.installOnProvidersPage", "Install it on the Providers page that opened in cmux.")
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
