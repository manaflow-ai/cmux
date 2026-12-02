import CmuxNextControl
import CmuxNextEngine
import CmuxNextSettings
import Foundation

/// The dialogs the engine's agent chats wait on, for the control socket (`feed.list`,
/// `feed.permission.reply`): `cmux agents dialog list|answer` and `cmux agents wait --until dialog`.
///
/// - A list is every chat's pending request from the engine's thread list (the Chief's own threads
///   are left out: the Chief answers those).
/// - A permission is only denied here. An allow is the person's own: the caller is a script or
///   another agent, so it is refused (the chat's approval card or its banner allows).
/// - A question, and any request only the person may answer, is answered in the chat; a reply from
///   here is refused.
@MainActor
enum EngineDialogs {
    static func list(services: AppServices?) async -> JSONValue {
        guard let services else { return .object(["items": .array([])]) }
        let tabs = services.agentTabs // the agent tabs resolve the engine
        guard let chats = EngineChats.shared else { return .object(["items": .array([])]) }
        let rows = chats.pendingRows()
        let items: [JSONValue] = rows.compactMap { row in
            guard let request = row.pendingRuntimeRequest, !row.isChief else { return nil }
            return .object([
                "id": .string(request.id), "request_id": .string(request.id), "status": "pending", "source": "engine",
                "session_id": .string(row.id), "agent_session": .string(row.id), "session_name": row.title.isEmpty ? .null : .string(row.title),
                "title": .string(row.waitsOnApproval ? EngineChatStrings.approvalSummary(kind: request.kind) : EngineChatStrings.waitsOnAnswer),
                "tab_id": tabs.engineTab(showing: row.id).map(JSONValue.string) ?? .null, "kind": .string(row.waitsOnApproval ? "permissionRequest" : "question"),
                "tool": .string(request.kind),
            ])
        }
        return .object(["items": .array(items)])
    }

    /// Denies a pending permission: `{request_id, mode: "deny"}`.
    static func replyPermission(services: AppServices?, _ params: [String: JSONValue]) async throws -> JSONValue {
        _ = services?.agentTabs
        let chats = EngineChats.shared
        guard let id = params["request_id"]?.stringValue, !id.isEmpty else {
            throw ControlError.invalidParams(text("agentDialogs.noRequest", "The reply needs `request_id`"))
        }
        guard params["mode"]?.stringValue == "deny" else {
            throw ControlError(code: "person_required", message: text("agentDialogs.allowRefused",
                "Approve this in the cmux window; from here you can only deny it"), data: ["request_id": .string(id)])
        }
        guard let chats, let row = chats.pendingRows().first(where: { $0.pendingRuntimeRequest?.id == id }), !row.isChief else {
            throw ControlError(code: "not_found", message: String(format: text("agentDialogs.notFound",
                "No pending dialog %@; it may have been answered or ended"), id))
        }
        guard row.waitsOnApproval else {
            throw ControlError(code: "person_required", message: text("agentDialogs.notPerson", "Answer this question in the cmux window"),
                               data: ["request_id": .string(id)])
        }
        do {
            try await chats.dispatch(EngineThreadCommand.respond(thread: row.id, request: id, decision: "decline"))
        } catch {
            throw ControlError(code: "refused", message: String(format: text("agentDialogs.refused", "The agent daemon refused the reply to %@"), id))
        }
        return .object(["request_id": .string(id), "status": "denied"])
    }

    nonisolated private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "AgentDialogs", bundle: .module.inAppLanguage)
    }
}
