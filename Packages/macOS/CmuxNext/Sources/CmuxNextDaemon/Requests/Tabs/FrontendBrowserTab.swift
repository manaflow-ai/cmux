import Foundation

public enum BrowserEngine: String, Sendable, Hashable, Codable {
    case webkit, cef
}

/// Browser tab the app renders itself (`frontend-browser-tabs-v1`). The
/// daemon persists and restores it but never attaches or renders it.
public struct NewFrontendBrowserTabRequest: DaemonRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var surface: SurfaceID
        public var tabResourceID: ResourceID?
        public var contentResourceID: ResourceID?
        enum CodingKeys: String, CodingKey {
            case surface
            case tabResourceID = "tab_resource_id"
            case contentResourceID = "content_resource_id"
        }
    }
    public static let command = "new-frontend-browser-tab"
    public static let requiredCapability: String? = DaemonCapability.frontendBrowserTabs.rawValue
    public var url: String
    public var engine: BrowserEngine
    public var pane: PaneID?
    /// `frontend-browser-tab-workspace-v1`, instead of `pane`: the tab goes in this workspace's pane, or in a
    /// first pane the daemon makes when it has none, so no terminal is needed to host it.
    public var workspace: WorkspaceHandle?
    public var title: String?
    public var faviconURL: String?
    public var profileID: String?
    public var cols: Int?
    public var rows: Int?
    /// `frontend-browser-activate-v1`: `false` keeps the pane's active tab (an automation's
    /// background tab); nil (omitted) makes the new tab active.
    public var activate: Bool?
    /// `frontend-browser-insert-after-v1`: the new tab goes right after this
    /// tab of the pane (a link's opener, or its last child) instead of at the end.
    public var after: SurfaceID?
    /// `frontend-browser-tab-keys-v1`: a request with the same key answers
    /// the tab the first one made (`replayed`), so a retry never makes two.
    public var idempotencyKey: String?
    /// `frontend-browser-tab-split-v1`, with `pane`: the tab opens in a new pane split from it, in
    /// one daemon commit and one `pane-added` delta; `pane` never lists it (a link opened to the right).
    public var split: ConversationTabSplit?

    public init(url: String, engine: BrowserEngine, pane: PaneID? = nil, workspace: WorkspaceHandle? = nil, title: String? = nil, faviconURL: String? = nil,
                profileID: String? = nil, size: CellSize? = nil, activate: Bool? = nil, after: SurfaceID? = nil,
                split: ConversationTabSplit? = nil) {
        self.url = url
        self.engine = engine
        self.pane = pane
        self.workspace = workspace
        self.title = title
        self.faviconURL = faviconURL
        self.profileID = profileID
        self.cols = size?.cols
        self.rows = size?.rows
        self.activate = activate
        self.after = after
        self.split = split
    }
}

/// Records navigation of a frontend-rendered browser tab. Emits
/// `title-changed` (title) and `tab-changed`.
extension UpdateFrontendBrowserTabRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var surface: SurfaceID
        public var url: String
        public var title: String?
        public var faviconURL: String?
        public var changed: Bool
        enum CodingKeys: String, CodingKey {
            case surface, url, title, changed
            case faviconURL = "favicon_url"
        }
    }
}

/// Moves a frontend-rendered browser tab to another browser profile in place
/// (`frontend-browser-tab-profile-v1`): the tab keeps its surface, id and
/// position; `tab-changed` carries the new `browser_profile_id`.
public struct SetFrontendBrowserTabProfileRequest: DaemonRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var surface: SurfaceID
        public var profileID: String?
        public var changed: Bool
        enum CodingKeys: String, CodingKey {
            case surface, changed
            case profileID = "profile_id"
        }
    }
    public static let command = "update-frontend-browser-tab"
    public static let requiredCapability: String? = DaemonCapability.frontendBrowserTabProfile.rawValue
    public var surface: SurfaceID
    /// `default` or a lowercase UUID.
    public var profileID: String

    public init(surface: SurfaceID, profileID: String) {
        self.surface = surface
        self.profileID = profileID
    }

    enum CodingKeys: String, CodingKey {
        case surface
        case profileID = "profile_id"
    }
}

/// Makes a frontend-rendered browser tab an agent's own (`frontend-browser-tab-agent-v1`): the
/// daemon names the agent in `browser list` (`extra.agent`) and closes the tab after 30 minutes
/// unused; a tab it already owns has its idle period restarted. The app sends it for the tab
/// `cmux browser right --agent NAME` opened in the agent profile, never for the person's tabs.
public struct ClaimAgentBrowserTabRequest: DaemonRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var surface: SurfaceID
        public var agent: String?
    }
    public static let command = "update-frontend-browser-tab"
    public static let requiredCapability: String? = DaemonCapability.frontendBrowserTabAgent.rawValue
    public var surface: SurfaceID
    public var agent: String

    public init(surface: SurfaceID, agent: String) {
        self.surface = surface
        self.agent = agent
    }
}

/// The person comes first (`frontend-browser-tab-person-v1`): `inView` says the app shows the
/// tab now or stopped (a shown agent tab is never closed; off screen its idle period restarts),
/// and `person` says the person used it (it becomes theirs, never an agent's again).
public struct PersonBrowserTabRequest: DaemonRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var surface: SurfaceID
    }
    public static let command = "update-frontend-browser-tab"
    public static let requiredCapability: String? = DaemonCapability.frontendBrowserTabPerson.rawValue
    public var surface: SurfaceID
    public var inView: Bool?
    public var person: Bool?

    public init(surface: SurfaceID, inView: Bool? = nil, person: Bool? = nil) {
        self.surface = surface
        self.inView = inView
        self.person = person
    }

    enum CodingKeys: String, CodingKey {
        case surface, person
        case inView = "in_view"
    }
}

/// Moves a frontend-rendered browser tab to another engine in place
/// (`frontend-browser-tab-engine-v1`): the tab keeps its surface, id, position,
/// URL and profile; `tab-changed` carries the new `browser_engine`, and the app
/// re-makes the page on it.
public struct SetFrontendBrowserTabEngineRequest: DaemonRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var surface: SurfaceID
        public var engine: String?
        public var changed: Bool
    }
    public static let command = "update-frontend-browser-tab"
    public static let requiredCapability: String? = DaemonCapability.frontendBrowserTabEngine.rawValue
    public var surface: SurfaceID
    public var engine: BrowserEngine

    public init(surface: SurfaceID, engine: BrowserEngine) {
        self.surface = surface
        self.engine = engine
    }
}
