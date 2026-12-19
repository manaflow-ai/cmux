import Foundation

/// Zero-roundtrip framing and Sendable chat-name helpers used by ``RemoteAcpmuxWire``.
nonisolated enum RemoteAcpmuxFastFraming {
    enum ChatNameValue: Sendable {
        case string(String)
        case bool(Bool)
        case strings([String])

        var anyValue: Any {
            switch self {
            case .string(let value): value
            case .bool(let value): value
            case .strings(let value): value
            }
        }
    }

    static func sendableChatNames(_ summary: [String: Any]) -> [String: ChatNameValue] {
        // By Unicode scalars: one `Character` may stack any number of combining marks.
        func capped(_ text: String) -> String { String(String.UnicodeScalarView(text.unicodeScalars.prefix(4096))) }
        var names: [String: ChatNameValue] = [:]
        names.reserveCapacity(12)
        for key in ["sessionId", "title", "titleSource", "lastPrompt", "name", "harness", "family", "displayName"] {
            if let text = summary[key] as? String { names[key] = .string(capped(text)) }
        }
        // The turn state (`AgentTurnStateStore.remoteIndicators`): one short word and a flag, never anything else.
        if let indicator = summary["indicator"] as? String, indicator.utf8.count <= 16 { names["indicator"] = .string(indicator) }
        if let unread = summary["unread"] as? Bool { names["unread"] = .bool(unread) }
        if let former = summary["formerNames"] as? [Any] {
            names["formerNames"] = .strings(former.suffix(8).compactMap { ($0 as? String).map(capped) })
        }
        return names
    }

    static func extractAttachSummary(from result: Data, on wire: RemoteAcpmuxWire) -> [String: Any]? {
        let owed = wire.firstTokenIsOwed
        switch RemoteAcpmuxJSON.extractAttach(result, checkFirstToken: owed) {
        case .scanned(let sessionRange, let hasFirst):
            if owed && hasFirst { wire.tell("first token") }
            guard let sessionRange else { return nil }
            return (try? JSONSerialization.jsonObject(with: RemoteAcpmuxJSON.slice(result, range: sessionRange))) as? [String: Any]
        case .fallback:
            let object = (try? JSONSerialization.jsonObject(with: result)) as? [String: Any] ?? [:]
            if owed { wire.tellFirstToken(in: object) }
            return object["session"] as? [String: Any]
        case .invalid:
            return nil
        }
    }

    static func checkEventsFirstToken(in events: Data, on wire: RemoteAcpmuxWire) {
        guard wire.firstTokenIsOwed else { return }
        if let found = RemoteAcpmuxJSON.eventsPageHasFirstToken(events) {
            if found { wire.tell("first token") }
        } else {
            wire.tellFirstToken(in: (try? JSONSerialization.jsonObject(with: events)) as? [String: Any])
        }
    }

    static func pushRecord(_ data: Data, on wire: RemoteAcpmuxWire) {
        let owed = wire.firstTokenIsOwed
        switch RemoteAcpmuxJSON.validateRecord(data, checkFirstToken: owed) {
        case .raw(let range, let isFirst):
            wire.emit(RemoteAcpmuxJSON.notifyFrame(method: "_acpmux/event", params: data, range: range))
            if owed && isFirst { wire.tell("first token") }
        case .fallback:
            guard let record = try? JSONSerialization.jsonObject(with: data) else { return }
            wire.notify("_acpmux/event", record)
            if owed, RemoteAcpmuxWire.isFirstToken(record) { wire.tell("first token") }
        case .invalid:
            return
        }
    }

    static func pushPermission(_ data: Data, on wire: RemoteAcpmuxWire) {
        switch RemoteAcpmuxJSON.validateContainer(data) {
        case .raw(let range):
            wire.emit(RemoteAcpmuxJSON.notifyFrame(method: "_acpmux/permission_pending", params: data, range: range))
        case .fallback:
            guard let request = try? JSONSerialization.jsonObject(with: data) else { return }
            wire.notify("_acpmux/permission_pending", request)
        case .invalid:
            return
        }
    }

    static func pushChanged(_ data: Data, on wire: RemoteAcpmuxWire) {
        // A child's change (the daemon streams only this session's descendants): a new child
        // joins the chat's Subagents summary and the sidebar's tree.
        switch RemoteAcpmuxJSON.scanChanged(data) {
        case .raw(let range, let id, let sessionRange):
            if let id, let sessionRange,
               var session = (try? JSONSerialization.jsonObject(with: RemoteAcpmuxJSON.slice(data, range: sessionRange))) as? [String: Any] {
                // Noted under the session it was checked against, never the one its summary claims.
                if wire.names(id) { session["sessionId"] = id; wire.noteChat(session) } else { wire.noteLinks([session]) }
            }
            wire.emit(RemoteAcpmuxJSON.notifyFrame(method: "_acpmux/session_changed", params: data, range: range))
        case .fallback:
            guard let change = try? JSONSerialization.jsonObject(with: data) else { return }
            if let changed = change as? [String: Any], let session = changed["session"] as? [String: Any],
               let id = changed["sessionId"] as? String {
                // Noted under the session it was checked against, never the one its summary claims.
                if wire.names(id) { var session = session; session["sessionId"] = id; wire.noteChat(session) } else { wire.noteLinks([session]) }
            }
            wire.notify("_acpmux/session_changed", change)
        case .invalid:
            return
        }
    }

    static func pushPresence(_ data: Data, on wire: RemoteAcpmuxWire) {
        // Only this chat's set (the daemon streams no other's).
        switch RemoteAcpmuxJSON.scanPresence(data) {
        case .raw(let range, let sessionId):
            guard wire.names(sessionId) else { return }
            wire.emit(RemoteAcpmuxJSON.notifyFrame(method: "_acpmux/presence", params: data, range: range))
        case .fallback:
            guard let presence = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  wire.names(presence["sessionId"]) else { return }
            wire.notify("_acpmux/presence", presence)
        case .invalid:
            return
        }
    }
}
