import Foundation

/// The protocol's name and version, sent in ``RemoteLayerMessage/hello(_:)`` and ``RemoteLayerMessage/ready(_:)``.
/// A helper that answers another major version is ended with an error state (PROTOCOL.md, "Versions").
/// Version 2 adds helper-owned surfaces. Version 1 remains accepted so existing
/// one-pane helpers continue to work unchanged.
public let remoteLayerProtocolVersion = 2
public let supportedRemoteLayerProtocolVersions: Set<Int> = [1, 2]

/// One message between cmux (the host) and a helper. On the wire each is one line of JSON, an object whose `t`
/// names the case and whose other keys are the payload's (PROTOCOL.md). Unknown `t` values decode as
/// ``unknown(_:)`` so a newer peer's additions are skipped, never fatal.
public indirect enum RemoteLayerMessage: Equatable, Sendable {
    // MARK: cmux -> helper
    case hello(Hello)
    case geometry(Geometry)
    case appearance(Appearance)
    case focus(Focus)
    case activation(Activation)
    case mouse(Mouse)
    case scroll(Scroll)
    case gesture(Gesture)
    case key(Key)
    case text(TextInput)
    case edit(Edit)
    case drag(Drag)
    case accessibilityAction(AccessibilityAction)
    /// Where the helper's own elements stand in cmux's tree (RemoteLayerAccessibilityHostMessages.swift).
    case accessibilityHost(AccessibilityHost)
    case ping(Ping)
    case snapshot(SnapshotRequest)
    /// The helper's access to cmux changed (RemoteLayerAccessMessages.swift).
    case access(Access)
    case quit

    // MARK: helper -> cmux
    case ready(Ready)
    case context(Context)
    case ack(Ack)
    case resized(Resized)
    case fenceReleased(FenceReleased)
    case cursor(Cursor)
    case textState(TextState)
    case dragReply(DragReply)
    case accessibilityTree(AccessibilityTree)
    /// The helper's view as an element for cmux's tree, answering ``accessibilityHost(_:)``.
    case accessibilityElement(AccessibilityElement)
    /// An assistive app focused one of the helper's own elements: cmux gives the pane its keyboard.
    case accessibilityFocus
    case title(Title)
    case error(ErrorReport)
    case picture(Picture)
    /// The helper's context committed: cmux commits its window, so the window server shows the helper's new picture.
    case frame
    /// Asks cmux to show the person its card for an access level (RemoteLayerAccessRequestMessage.swift).
    case accessRequest(AccessRequest)
    /// The count on the helper's tab and its Settings row; 0 clears it. Pane-scoped (v2: in a `surface.message`).
    case badge(Badge)
    /// A notification from the helper, posted as cmux posts its own (marks the tab unread, follows the person's
    /// notification settings). Pane-scoped in a v2 `surface.message`; a bare one from a v2 helper goes on its first tab.
    case notify(Notify)
    /// Asks cmux to open a web link the way a link clicked in cmux opens (RemoteLayerOpenLinkMessage.swift).
    case openLink(OpenLink)

    // MARK: v2 helper runtime
    /// A message addressed to one surface of a shared helper process. The
    /// payload keeps the v1 message shape, so a v2 peer can route all of the
    /// existing input, drawing and access messages without duplicating them.
    case surface(id: String, message: RemoteLayerMessage)
    /// Opens a surface in an already-running helper process.
    case surfaceOpen(SurfaceOpen)
    /// Closes one surface while leaving its helper process available to other
    /// surfaces.
    case surfaceClose(SurfaceClose)
    /// Reports a surface lifecycle state.
    case surfaceState(SurfaceState)
    /// A helper asks cmux to create a pane for a new surface.
    case surfaceRequest(SurfaceRequest)
    /// App-level lifecycle notification shared by all surfaces.
    case lifecycle(Lifecycle)
    /// Asks cmux where the tabs behind some links are, and its answer (RemoteLayerTabMessages.swift).
    case tabsCheck(TabsCheck)
    case tabsStatus(TabsStatus)

    case unknown(String)
}

extension RemoteLayerMessage {
    /// The `t` of each case on the wire.
    public var type: String {
        switch self {
        case .hello: "hello"
        case .geometry: "geometry"
        case .appearance: "appearance"
        case .focus: "focus"
        case .activation: "activation"
        case .mouse: "mouse"
        case .scroll: "scroll"
        case .gesture: "gesture"
        case .key: "key"
        case .text: "text"
        case .edit: "edit"
        case .drag: "drag"
        case .accessibilityAction: "axAction"
        case .accessibilityHost: "axHost"
        case .ping: "ping"
        case .snapshot: "snapshot"
        case .access: "access"
        case .quit: "quit"
        case .ready: "ready"
        case .context: "context"
        case .ack: "ack"
        case .resized: "resized"
        case .fenceReleased: "fenceReleased"
        case .cursor: "cursor"
        case .textState: "textState"
        case .dragReply: "dragReply"
        case .accessibilityTree: "axTree"
        case .accessibilityElement: "axElement"
        case .accessibilityFocus: "axFocus"
        case .title: "title"
        case .error: "error"
        case .picture: "picture"
        case .frame: "frame"
        case .accessRequest: "accessRequest"
        case .badge: "badge"
        case .notify: "notify"
        case .openLink: "link.open"
        case .surface: "surface.message"
        case .surfaceOpen: "surface.open"
        case .surfaceClose: "surface.close"
        case .surfaceState: "surface"
        case .surfaceRequest: "surface.request"
        case .lifecycle: "lifecycle"
        case .tabsCheck: "tabs.check"
        case .tabsStatus: "tabs.status"
        case .unknown(let type): type
        }
    }

    /// The input sequence number a helper acknowledges, for the input cases; nil for the rest.
    public var inputSequence: UInt64? {
        switch self {
        case .mouse(let m): m.seq
        case .scroll(let s): s.seq
        case .gesture(let g): g.seq
        case .key(let k): k.seq
        case .text(let t): t.seq
        case .edit(let e): e.seq
        case .drag(let d): d.seq
        case .accessibilityAction(let a): a.seq
        case .ping(let p): p.seq
        case .surface(_, let message): message.inputSequence
        default: nil
        }
    }
}

// MARK: - Payloads, cmux -> helper

extension RemoteLayerMessage {
    /// Where the pane is and how it looks; the first message cmux sends.
    ///
    /// `canvas` (optional): cmux places a root layer larger than the pane by ``Resized/canvasHeight``, so the helper may
    /// draw on a canvas. Without it, the helper's root layer is the pane's size.
    ///
    /// `cmux` (optional, absent from an older cmux): what the helper may use of cmux itself (``CmuxAccess``).
    public struct Hello: Codable, Equatable, Sendable {
        public var version: Int
        public var versions: [Int]?
        public var geometry: Geometry
        public var appearance: Appearance
        public var focused: Bool
        public var active: Bool
        public var canvas: Bool?
        public var cmux: CmuxAccess?
        /// True when this cmux opens a helper's web links (``OpenLink``); an older cmux leaves it out, and a helper then
        /// opens them itself.
        public var links: Bool?
        /// True when this cmux answers ``TabsCheck``; an older cmux leaves it out and never answers.
        public var tabs: Bool?
        public init(version: Int = remoteLayerProtocolVersion, geometry: Geometry, appearance: Appearance, focused: Bool, active: Bool,
                    canvas: Bool? = nil, cmux: CmuxAccess? = nil) {
            self.version = version
            self.geometry = geometry
            self.appearance = appearance
            self.focused = focused
            self.active = active
            self.canvas = canvas
            self.cmux = cmux
        }
    }

    /// The pane's content size in points, its bottom-left corner in screen points (AppKit's screen space) and the
    /// backing scale of its screen. The helper sizes its view to `width` x `height` and draws at `scale`.
    ///
    /// `fence` (optional) numbers a resize cmux holds on screen until the helper draws it: cmux sent a fence port with
    /// that number to ``Ready/fenceInbox`` first, and its own frame with the pane's new size shows only together with
    /// the helper's commit that carries the port (PROTOCOL.md, "Resizing in step").
    public struct Geometry: Codable, Equatable, Sendable {
        public var width: Double
        public var height: Double
        public var screenX: Double
        public var screenY: Double
        public var scale: Double
        public var fence: UInt64?
        public init(width: Double, height: Double, screenX: Double, screenY: Double, scale: Double, fence: UInt64? = nil) {
            self.width = width
            self.height = height
            self.screenX = screenX
            self.screenY = screenY
            self.scale = scale
            self.fence = fence
        }

        /// The same place and size, without a fence (what a pane compares to see whether anything changed).
        public var unfenced: Geometry {
            var copy = self
            copy.fence = nil
            return copy
        }
    }

    /// cmux's look: light or dark, and the theme's colors (`#rrggbb`) so a helper can match the pane around it.
    public struct Appearance: Codable, Equatable, Sendable {
        public var dark: Bool
        public var background: String
        public var foreground: String
        public var accent: String
        public init(dark: Bool, background: String, foreground: String, accent: String) {
            self.dark = dark
            self.background = background
            self.foreground = foreground
            self.accent = accent
        }
    }

    /// The pane's view is (or stopped being) cmux's first responder: the helper's view gets the keyboard.
    public struct Focus: Codable, Equatable, Sendable {
        public var focused: Bool
        public init(focused: Bool) { self.focused = focused }
    }

    /// cmux's window is key and cmux is the active app: the helper draws its controls active.
    public struct Activation: Codable, Equatable, Sendable {
        public var active: Bool
        public init(active: Bool) { self.active = active }
    }
}
