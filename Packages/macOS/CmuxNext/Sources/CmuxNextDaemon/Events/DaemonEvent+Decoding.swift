public import Foundation
import CmuxNextCompat

extension DaemonEvent {
    /// Client transaction id this event echoes, if any.
    public var clientTransactionID: ClientTransactionID? {
        switch self {
        case .workspaceAdded(let d), .workspaceClosed(let d), .workspaceRenamed(let d), .workspaceMoved(let d),
             .workspaceChanged(let d): d.clientTransactionID
        case .screenAdded(let d), .screenClosed(let d), .screenRenamed(let d), .screenChanged(let d): d.clientTransactionID
        case .paneAdded(let d), .paneClosed(let d): d.clientTransactionID
        case .tabAdded(let d), .tabClosed(let d), .tabRenamed(let d), .tabChanged(let d): d.clientTransactionID
        case .treeChanged(let transaction), .layoutChanged(_, _, let transaction): transaction
        case .conversationChanged(let event): event.transaction
        default: nil
        }
    }

    /// Decodes one subscribe-stream line whose `event` field is `name`.
    public static func decode(name: String, line: Data) -> DaemonEvent {
        if let fast = DaemonEventFastDecoder.decode(name: name, line: line) { return fast }
        return JSONCoders.withDefaultDecoder { decoder in
        func payload() -> JSONValue { (try? decoder.decode(JSONValue.self, from: line)) ?? .null }
        func d<T: Decodable>(_ type: T.Type) throws -> T { try decoder.decode(T.self, from: line) }
        do {
            switch name {
            case "apps-agent-inventory-demand":
                return .unknown(name: name, payload: AgentInventoryProviderDemand.payload(line: line))
            case "agent-inventory-changed", "agent-inventory-watch-ended":
                return .unknown(name: name, payload: AgentInventoryWatchEvent.decode(name: name, line: line)?.payload ?? .null)
            case "screen-device-changed": return .screenDeviceChanged(try d(EventPayload.ScreenDeviceChanged.self).id)
            case "workspace-added": return .workspaceAdded(try decodeWorkspaceDelta(line, decoder: decoder))
            case "workspace-closed": return .workspaceClosed(try d(WorkspaceDelta.self))
            case "workspace-renamed": return .workspaceRenamed(try decodeWorkspaceDelta(line, decoder: decoder))
            case "workspace-moved": return .workspaceMoved(try decodeWorkspaceDelta(line, decoder: decoder))
            case "workspace-changed": return .workspaceChanged(try decodeWorkspaceDelta(line, decoder: decoder))
            case "screen-added": return .screenAdded(try decodeScreenDelta(line, decoder: decoder))
            case "screen-closed": return .screenClosed(try d(ScreenDelta.self))
            case "screen-renamed": return .screenRenamed(try decodeScreenDelta(line, decoder: decoder))
            case "screen-changed": return .screenChanged(try decodeScreenDelta(line, decoder: decoder))
            case "pane-added": return .paneAdded(try d(PaneDelta.self))
            case "pane-closed": return .paneClosed(try d(PaneDelta.self))
            case "tab-added": return .tabAdded(try d(TabDelta.self))
            case "tab-closed": return .tabClosed(try d(TabDelta.self))
            case "tab-renamed": return .tabRenamed(try d(TabDelta.self))
            case "tab-changed": return .tabChanged(try d(TabDelta.self))
            case "selection-changed": return .selectionChanged(try d(SelectionDelta.self))
            case "workspace-presentation-changed": return .workspacePresentationChanged(try d(WorkspacePresentationDelta.self))
            case "tree-changed": return .treeChanged(transaction: try d(EventPayload.TransactionField.self).clientTransactionID)
            // The daemon's last workspace closed (`exit` in an SSH machine's only shell; a
            // machine's daemon has no home workspace). A daemon before the fix that keeps the
            // `tree-changed` ahead of it sends no other word of that close, so this reads the
            // tree again: the store drops the workspace instead of keeping it with a dead tab.
            case "empty": return .treeChanged(transaction: nil)
            // Personal state (`profiles-v1`) changed: the store refetches
            // `list-personal` alone (a group fold must not refetch the tree).
            case "personal-changed": return .personalChanged
            case "layout-changed":
                let e = try d(EventPayload.ScreenField.self)
                // `layout-delta-v1`: the screen's layout fields, flat. A
                // payload that does not decode refetches, like no payload.
                let layout = e.hasLayout ? try? d(ScreenLayoutDelta.self) : nil
                return .layoutChanged(screen: e.screen, layout: layout, transaction: e.clientTransactionID)
            case "title-changed":
                // `text` and `activity` are the daemon's split (D2); a daemon from before them sends the raw title only.
                let e = try d(EventPayload.TitleChanged.self)
                return .titleChanged(surface: e.surface, title: e.text ?? e.title ?? "",
                                     activity: e.activity.flatMap(TerminalTitle.Activity.init(rawValue:)))
            case "surface-resized":
                let e = try d(EventPayload.SurfaceResized.self)
                return .surfaceResized(surface: e.surface, size: CellSize(cols: e.cols, rows: e.rows))
            case "surface-exited": return .surfaceExited(surface: try d(EventPayload.SurfaceField.self).surface)
            case "scroll-changed":
                let e = try d(EventPayload.ScrollChanged.self)
                return .scrollChanged(surface: e.surface, offset: e.offset, atBottom: e.atBottom)
            case "bell": return .bell(surface: try d(EventPayload.SurfaceField.self).surface)
            case "notification": return .notification(try d(DaemonNotification.self))
            case "agent-changed": return .agentChanged(try d(AgentStatus.self))
            case "agent-presence-changed": return .agentPresenceChanged(try d(AgentPresence.self))
            case "frontend-projection-changed": return .frontendProjectionChanged(try d(ProjectionChange.self))
            case "terminal-registry-changed":
                return .terminalRegistryChanged(revision: try d(EventPayload.TerminalRegistryChanged.self).terminalRevision)
            case "bookmarks-changed":
                let e = try d(EventPayload.BookmarksChanged.self)
                return .bookmarksChanged(browserProfileID: e.browserProfileID, revision: e.revision ?? 0)
            case "history-changed":
                let e = try d(EventPayload.HistoryChanged.self)
                return .historyChanged(revision: e.revision, kinds: e.kinds ?? [])
            case "keybindings-changed":
                return .keybindingsChanged(revision: try d(EventPayload.KeybindingsChanged.self).revision)
            case "agent-session-share-changed":
                return .agentSessionShareChanged(session: try d(EventPayload.SessionField.self).session)
            case "conversation-changed": return .conversationChanged(try d(ConversationEvent.self))
            case "conversation-typing": return .conversationTyping(try d(ConversationTyping.self))
            case "conversation-draft": return .conversationDraft(try d(ConversationDraft.self))
            case "conversation-live": return .conversationLive(try d(ConversationLive.self))
            case "conversation-run-changed": return .conversationRunChanged(try d(ConversationRunChanged.self))
            case "terminal-clipboard-read": return .terminalClipboardRead(try d(TerminalClipboardRead.self))
            case "terminal-clipboard-read-cancelled":
                return .terminalClipboardReadCancelled(requestID: try d(EventPayload.RequestField.self).requestID)
            case _ where CloudConversationsEvent.eventNames.contains(name):
                guard let event = try CloudConversationsEvent.decode(name: name, line: line, decoder: decoder) else {
                    return .unknown(name: name, payload: payload())
                }
                return .cloudConversations(event)
            case "client-attached", "client-changed", "client-detached", "client-list-invalidated":
                return .client(name: name, payload: payload())
            // The request id is a random u64: JSONValue numbers are Double (53 bits), so the exact id
            // goes along as a decimal string (`request_id`) for `pairing-response` (cx-hnmbt.2).
            case "pairing-requested", "pairing-resolved":
                let id = try d(EventPayload.PairingRequest.self).request
                guard case .object(var fields) = payload() else { return .unknown(name: name, payload: .null) }
                fields["request_id"] = .string(String(id))
                return .unknown(name: name, payload: .object(fields))
            case "overflow": return .overflow(try d(EventPayload.OverflowEvent.self).error ?? "overflow")
            case "daemon-shutdown": return .daemonShutdown
            case LineTransport.streamEvent:
                guard let item = SessionStreamItem.decode(line) else { return .unknown(name: name, payload: .null) }
                return .sessionState(item)
            default: return .unknown(name: name, payload: payload())
            }
        } catch {
            return .unknown(name: name, payload: payload())
        }
        }
    }
    private static func decodeScreenDelta(_ line: Data, decoder: JSONDecoder) throws -> ScreenDelta {
        var delta = try decoder.decode(ScreenDelta.self, from: line)
        switch DaemonEventRevisionScanner.screenLayoutRevision(in: line) {
        case .override(let revision):
            delta.entity.layoutRevision = revision
        case .noOverride:
            break
        case .fallback:
            if let envelope = try? decoder.decode(EventPayload.ScreenEntityRevision.self, from: line) {
                delta.entity.layoutRevision = envelope.entity?.layoutRevision
            }
        }
        return delta
    }

    private static func decodeWorkspaceDelta(_ line: Data, decoder: JSONDecoder) throws -> WorkspaceDelta {
        var delta = try decoder.decode(WorkspaceDelta.self, from: line)
        let revisions: [UInt64?]?
        switch DaemonEventRevisionScanner.workspaceScreenLayoutRevisions(in: line) {
        case .revisions(let values): revisions = values
        case .noOverride: revisions = nil
        case .fallback:
            revisions = (try? decoder.decode(EventPayload.WorkspaceEntityRevisions.self, from: line))?.entity?.screens?.map(\.layoutRevision)
        }
        if let revisions {
            var revIter = revisions.makeIterator()
            delta.entity.screens = delta.entity.screens.map { screen in
                var copy = screen
                copy.layoutRevision = revIter.next() ?? nil
                return copy
            }
        }
        return delta
    }
}

/// Minimal payload shapes for events whose fields map onto enum cases.
private enum EventPayload {
    struct ScreenRevisionValue: Decodable {
        var layoutRevision: UInt64?
        enum CodingKeys: String, CodingKey { case layoutRevision = "layout_revision" }
    }

    struct ScreenEntityRevision: Decodable {
        var entity: ScreenRevisionValue?
    }

    struct WorkspaceScreensRevision: Decodable {
        var screens: [ScreenRevisionValue]?
    }

    struct WorkspaceEntityRevisions: Decodable {
        var entity: WorkspaceScreensRevision?
    }
    struct ScreenDeviceChanged: Decodable {
        var id: String?
        enum CodingKeys: String, CodingKey { case id = "screen_device_id" }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let raw = try c.decode(String?.self, forKey: .id)
            id = DaemonIdentity.normalizedScreenDeviceID(raw)
            if raw != nil && id == nil {
                throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "Screen device identity must be a UUID")
            }
        }
    }

    struct HistoryChanged: Decodable {
        var revision: UInt64
        var kinds: [String]?
    }

    struct PairingRequest: Decodable {
        var request: UInt64
    }

    struct KeybindingsChanged: Decodable {
        var revision: UInt64
    }

    struct SessionField: Decodable {
        var session: String
    }

    struct BookmarksChanged: Decodable {
        var browserProfileID: String
        var revision: UInt64?
        enum CodingKeys: String, CodingKey {
            case browserProfileID = "browser_profile_id"
            case revision = "bookmarks_revision"
        }
    }

    struct ScreenField: Decodable {
        var screen: ScreenID
        var clientTransactionID: ClientTransactionID?
        /// The event carries a screen layout (`layout-changed` with `layout-delta-v1`).
        var hasLayout: Bool
        enum CodingKeys: String, CodingKey {
            case screen, layout
            case clientTransactionID = "transaction"
        }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            screen = try c.decode(ScreenID.self, forKey: .screen)
            clientTransactionID = try c.decodeIfPresent(ClientTransactionID.self, forKey: .clientTransactionID)
            hasLayout = c.contains(.layout)
        }
    }

    struct TransactionField: Decodable {
        var clientTransactionID: ClientTransactionID?
        enum CodingKeys: String, CodingKey { case clientTransactionID = "transaction" }
    }

    struct SurfaceField: Decodable { var surface: SurfaceID }

    struct RequestField: Decodable {
        var requestID: String
        enum CodingKeys: String, CodingKey { case requestID = "request_id" }
    }

    struct TitleChanged: Decodable {
        var surface: SurfaceID
        var title: String?
        var text: String?
        var activity: String?
    }

    struct SurfaceResized: Decodable {
        var surface: SurfaceID
        var cols: Int
        var rows: Int
    }

    struct ScrollChanged: Decodable {
        var surface: SurfaceID
        var offset: UInt64
        var atBottom: Bool
        enum CodingKeys: String, CodingKey {
            case surface, offset
            case atBottom = "at_bottom"
        }
    }

    struct TerminalRegistryChanged: Decodable {
        var terminalRevision: UInt64
        enum CodingKeys: String, CodingKey { case terminalRevision = "terminal_revision" }
    }

    struct OverflowEvent: Decodable { var error: String? }
}
