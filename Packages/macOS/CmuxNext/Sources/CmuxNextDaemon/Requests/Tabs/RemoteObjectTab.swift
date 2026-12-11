import Foundation

/// `new-remote-tab` (`remote-object-tabs-v1`): the one remote-object reference tab, of a terminal or a detached
/// conversation on another session. The request is generated (swift_app/bindings.json); its reply and the
/// `RemoteTerminalRef` init are here.
extension NewRemoteTabRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var surface: SurfaceID
        public var tabResourceID: ResourceID?
        enum CodingKeys: String, CodingKey {
            case surface
            case tabResourceID = "tab_resource_id"
        }

        /// The tab's key in the app: its resource id, else `surface:<surface>`.
        public var tabKey: String { tabResourceID?.rawValue ?? "surface:\(surface.rawValue)" }
    }

    public init(_ ref: RemoteTerminalRef, pane: PaneID? = nil, title: String? = nil, size: CellSize? = nil, split: ConversationTabSplit? = nil) {
        self.init(
            sessionID: ref.sessionID, sessionName: ref.sessionName, kind: ref.kind.rawValue, id: ref.objectID,
            pane: pane, title: title, cols: size?.cols, rows: size?.rows, split: split
        )
    }
}

/// A detached conversation (`detached-conversations-v1`): a chat of this session with no tab here, which another
/// session's layout shows through a remote-object reference. `surface` is its stable handle for the
/// `agent-session-*` verbs (start, attach, trust); `session` is its acpmux session once a start bound one.
public struct DetachedConversation: Decodable, Sendable, Equatable {
    public var id: String
    public var surface: SurfaceID
    public var session: String?
    public var harness: String?
}

extension NewDetachedConversationRequest {
    public typealias Response = DetachedConversation
}

extension DetachedConversationRequest {
    public typealias Response = DetachedConversation
}
