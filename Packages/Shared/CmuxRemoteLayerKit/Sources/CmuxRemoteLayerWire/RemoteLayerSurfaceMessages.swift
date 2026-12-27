import Foundation

/// A stable id for one pane hosted by a shared helper process.
public typealias RemoteLayerSurfaceID = String

extension RemoteLayerMessage {
    /// The v2 surface-open handshake. `args` are the arguments for this
    /// surface and are intentionally separate from the helper process launch
    /// arguments.
    ///
    /// `id` names the surface on this connection only and is new each time. `instance` is the tab the surface is: the
    /// same after the helper or cmux restarts and when the closed tab comes back, new for each new tab. `link` is that
    /// tab's `cmux://tab/` link. Both are absent when the tab does not last, and from an older cmux.
    ///
    /// `temporary` says why there is none when the helper should not use or save real data: `preview` (a new build the
    /// person has not chosen to use) or `incognito` (a tab of an incognito window). Advice, not protection.
    public struct SurfaceOpen: Codable, Equatable, Sendable {
        public var id: RemoteLayerSurfaceID
        public var geometry: Geometry
        public var appearance: Appearance
        public var focus: Focus
        public var args: [String]
        public var instance: String?
        public var link: String?
        public var temporary: String?

        public init(id: RemoteLayerSurfaceID, geometry: Geometry, appearance: Appearance,
                    focus: Focus, args: [String] = [], instance: String? = nil, link: String? = nil, temporary: String? = nil) {
            self.id = id
            self.geometry = geometry
            self.appearance = appearance
            self.focus = focus
            self.args = args
            self.instance = instance
            self.link = link
            self.temporary = temporary
        }
    }

    public struct SurfaceClose: Codable, Equatable, Sendable {
        public var id: RemoteLayerSurfaceID
        public var reason: String?

        public init(id: RemoteLayerSurfaceID, reason: String? = nil) {
            self.id = id
            self.reason = reason
        }
    }

    public enum SurfaceStateValue: String, Codable, Sendable {
        case focused
        case visible
        case hidden
        case closed
        /// Future cmux versions may add a state. SDK clients can keep the
        /// surface safe and paused when they receive it.
        case unknown

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: raw) ?? .unknown
        }
    }

    public enum SurfaceStateReason: String, Codable, Sendable {
        case tabSwitched = "tab_switched"
        case workspaceSwitched = "workspace_switched"
        case windowMinimized = "window_minimized"
        case occluded
        case appHidden = "app_hidden"
        case unknown

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: raw) ?? .unknown
        }
    }

    public struct SurfaceState: Codable, Equatable, Sendable {
        public var id: RemoteLayerSurfaceID
        public var state: SurfaceStateValue
        public var reason: SurfaceStateReason?

        public init(id: RemoteLayerSurfaceID, state: SurfaceStateValue, reason: SurfaceStateReason? = nil) {
            self.id = id
            self.state = state
            self.reason = reason
        }
    }

    /// A helper request for cmux to create a pane. cmux responds by opening a
    /// surface on the same helper process.
    public struct SurfaceRequest: Codable, Equatable, Sendable {
        public var args: [String]
        public var title: String?

        public init(args: [String] = [], title: String? = nil) {
            self.args = args
            self.title = title
        }
    }

    public enum LifecycleEvent: String, Codable, Sendable {
        case appearance
        case cmuxActive
        case cmuxInactive
        case idle
        case resumed
        case willQuit
        case accessChanged
        case unknown

        public init(from decoder: any Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Self(rawValue: raw) ?? .unknown
        }
    }

    public struct Lifecycle: Codable, Equatable, Sendable {
        public var event: LifecycleEvent
        public var appearance: Appearance?
        public var access: Access?

        public init(event: LifecycleEvent, appearance: Appearance? = nil, access: Access? = nil) {
            self.event = event
            self.appearance = appearance
            self.access = access
        }
    }

    /// The v2 envelope used for all messages after `surface.open`. Keeping the
    /// v1 payload nested makes the compatibility path explicit and lets old
    /// helpers continue to decode their original messages byte-for-byte.
    public struct SurfaceEnvelope: Codable, Equatable, Sendable {
        public var id: RemoteLayerSurfaceID
        public var message: RemoteLayerMessage

        public init(id: RemoteLayerSurfaceID, message: RemoteLayerMessage) {
            self.id = id
            self.message = message
        }
    }
}
