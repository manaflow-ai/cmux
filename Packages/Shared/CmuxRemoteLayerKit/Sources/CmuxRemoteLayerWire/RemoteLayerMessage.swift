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
    case title(Title)
    case error(ErrorReport)
    case picture(Picture)
    /// The helper's context committed: cmux commits its window, so the window server shows the helper's new picture.
    case frame
    /// Asks cmux to show the person its card for an access level (RemoteLayerAccessRequestMessage.swift).
    case accessRequest(AccessRequest)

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
        case .title: "title"
        case .error: "error"
        case .picture: "picture"
        case .frame: "frame"
        case .accessRequest: "accessRequest"
        case .surface: "surface.message"
        case .surfaceOpen: "surface.open"
        case .surfaceClose: "surface.close"
        case .surfaceState: "surface"
        case .surfaceRequest: "surface.request"
        case .lifecycle: "lifecycle"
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
        public var geometry: Geometry
        public var appearance: Appearance
        public var focused: Bool
        public var active: Bool
        public var canvas: Bool?
        public var cmux: CmuxAccess?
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

    public enum MouseKind: String, Codable, Sendable {
        case down, up, dragged, moved, entered, exited
    }

    /// A mouse event at `x`, `y` in points from the view's top-left corner. `button` 0 left, 1 right, 2 other (with
    /// `buttonNumber`). `modifiers` is `NSEvent.ModifierFlags.rawValue`.
    public struct Mouse: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var kind: MouseKind
        public var x: Double
        public var y: Double
        public var button: Int
        public var buttonNumber: Int
        public var clicks: Int
        public var modifiers: UInt
        public var pressure: Double
        public init(seq: UInt64, kind: MouseKind, x: Double, y: Double, button: Int = 0, buttonNumber: Int = 0, clicks: Int = 0,
                    modifiers: UInt = 0, pressure: Double = 0) {
            self.seq = seq
            self.kind = kind
            self.x = x
            self.y = y
            self.button = button
            self.buttonNumber = buttonNumber
            self.clicks = clicks
            self.modifiers = modifiers
            self.pressure = pressure
        }
    }

    /// A scroll: `dx`, `dy` as `NSEvent.scrollingDeltaX/Y`, `precise` for a trackpad or Magic Mouse, `phase` and
    /// `momentum` as `NSEvent.Phase.rawValue` (a trackpad's touch phase and its inertia after the fingers lift).
    public struct Scroll: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var x: Double
        public var y: Double
        public var dx: Double
        public var dy: Double
        public var precise: Bool
        public var phase: UInt
        public var momentum: UInt
        public var modifiers: UInt
        public init(seq: UInt64, x: Double, y: Double, dx: Double, dy: Double, precise: Bool, phase: UInt = 0, momentum: UInt = 0,
                    modifiers: UInt = 0) {
            self.seq = seq
            self.x = x
            self.y = y
            self.dx = dx
            self.dy = dy
            self.precise = precise
            self.phase = phase
            self.momentum = momentum
            self.modifiers = modifiers
        }
    }

    public enum GestureKind: String, Codable, Sendable {
        /// Pinch: `magnification`.
        case magnify
        /// Two-finger rotate: `rotation` in degrees.
        case rotate
        /// Three-finger swipe: `dx`, `dy` (-1, 0 or 1).
        case swipe
        /// Two-finger double tap (or Magic Mouse one-finger double tap).
        case smartMagnify
        /// Force Touch: `pressure` 0...1 within `stage` (0 none, 1 click, 2 force click).
        case pressure
    }

    /// A trackpad gesture at `x`, `y` (points from the top left). `phase` is `NSEvent.Phase.rawValue`.
    public struct Gesture: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var kind: GestureKind
        public var x: Double
        public var y: Double
        public var phase: UInt
        public var magnification: Double
        public var rotation: Double
        public var dx: Double
        public var dy: Double
        public var pressure: Double
        public var stage: Int
        public var modifiers: UInt
        public init(seq: UInt64, kind: GestureKind, x: Double, y: Double, phase: UInt = 0, magnification: Double = 0, rotation: Double = 0,
                    dx: Double = 0, dy: Double = 0, pressure: Double = 0, stage: Int = 0, modifiers: UInt = 0) {
            self.seq = seq
            self.kind = kind
            self.x = x
            self.y = y
            self.phase = phase
            self.magnification = magnification
            self.rotation = rotation
            self.dx = dx
            self.dy = dy
            self.pressure = pressure
            self.stage = stage
            self.modifiers = modifiers
        }
    }

    public enum KeyKind: String, Codable, Sendable {
        case down, up, flagsChanged
    }

    /// A raw key event, for a helper whose focused view is not a text input client (a game, a canvas, a terminal).
    /// Text views get ``TextInput`` instead: cmux runs the input method and sends what it produced.
    public struct Key: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var kind: KeyKind
        public var keyCode: UInt16
        public var characters: String
        public var charactersIgnoringModifiers: String
        public var modifiers: UInt
        public var isRepeat: Bool
        public init(seq: UInt64, kind: KeyKind, keyCode: UInt16, characters: String = "", charactersIgnoringModifiers: String = "",
                    modifiers: UInt = 0, isRepeat: Bool = false) {
            self.seq = seq
            self.kind = kind
            self.keyCode = keyCode
            self.characters = characters
            self.charactersIgnoringModifiers = charactersIgnoringModifiers
            self.modifiers = modifiers
            self.isRepeat = isRepeat
        }
    }

    public enum TextOperation: String, Codable, Sendable {
        /// `insertText(_:replacementRange:)`: `text`, `replacementLocation`/`Length`.
        case insert
        /// `setMarkedText(_:selectedRange:replacementRange:)`: an input method's composition.
        case mark
        /// `unmarkText()`.
        case unmark
        /// `doCommand(by:)` with the selector `command` (`insertNewline:`, `moveLeft:`, `deleteBackward:`).
        case command
    }

    /// What cmux's input method context produced for a key, applied to the helper's first responder
    /// (`NSTextInputClient`). Ranges use `NSNotFound` as "none", as AppKit does.
    public struct TextInput: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var op: TextOperation
        public var text: String
        public var command: String
        public var selectedLocation: Int
        public var selectedLength: Int
        public var replacementLocation: Int
        public var replacementLength: Int
        public init(seq: UInt64, op: TextOperation, text: String = "", command: String = "", selectedLocation: Int = 0,
                    selectedLength: Int = 0, replacementLocation: Int = Int(Int32.max), replacementLength: Int = 0) {
            self.seq = seq
            self.op = op
            self.text = text
            self.command = command
            self.selectedLocation = selectedLocation
            self.selectedLength = selectedLength
            self.replacementLocation = replacementLocation
            self.replacementLength = replacementLength
        }
    }

    /// An Edit menu or responder action (`copy:`, `paste:`, `selectAll:`, `undo:`, `redo:`, `cut:`, `delete:`) aimed at
    /// the pane: the helper sends it down its responder chain.
    public struct Edit: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var action: String
        public init(seq: UInt64, action: String) {
            self.seq = seq
            self.action = action
        }
    }

    public enum DragPhase: String, Codable, Sendable {
        case enter, update, exit, drop
    }

    /// One item of a drag's pasteboard: a UTI (`public.utf8-plain-text`, `public.file-url`, `public.png`) and its value
    /// as text or base64 bytes.
    public struct DragItem: Codable, Equatable, Sendable {
        public var type: String
        public var string: String?
        public var base64: String?
        public init(type: String, string: String? = nil, base64: String? = nil) {
            self.type = type
            self.string = string
            self.base64 = base64
        }
    }

    /// A drag over the pane. `operations` is `NSDragOperation.rawValue` the source allows; `items` (enter and drop)
    /// the dragged pasteboard's first item, its types each once.
    public struct Drag: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var phase: DragPhase
        public var x: Double
        public var y: Double
        public var operations: UInt
        public var items: [DragItem]
        public init(seq: UInt64, phase: DragPhase, x: Double, y: Double, operations: UInt, items: [DragItem] = []) {
            self.seq = seq
            self.phase = phase
            self.x = x
            self.y = y
            self.operations = operations
            self.items = items
        }
    }

    public enum AccessibilityVerb: String, Codable, Sendable {
        case press, focus, increment, decrement
    }

    /// VoiceOver (or another assistive app) acted on node `id` of the helper's last ``AccessibilityTree``.
    public struct AccessibilityAction: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var id: Int
        public var verb: AccessibilityVerb
        public init(seq: UInt64, id: Int, verb: AccessibilityVerb) {
            self.seq = seq
            self.id = id
            self.verb = verb
        }
    }

    /// A liveness check; the helper answers ``Ack`` with the same `seq` from its main thread.
    public struct Ping: Codable, Equatable, Sendable {
        public var seq: UInt64
        public init(seq: UInt64) { self.seq = seq }
    }

    /// cmux wants an image of the helper's view, for a screenshot of the window (the window server leaves a hosted
    /// context out of a window's image). The helper answers ``Picture`` with the same `id`; a helper that does not
    /// know the message ignores it, and the screenshot marks the pane as not captured. Not input: no ack, no hang check.
    public struct SnapshotRequest: Codable, Equatable, Sendable {
        public var id: UInt64
        public init(id: UInt64) { self.id = id }
    }
}

// MARK: - Payloads, helper -> cmux

extension RemoteLayerMessage {
    /// The helper is up: its protocol version, pid and a display name for the tab. `fenceInbox` (optional) is the
    /// bootstrap name where the helper takes resize fences with deadlines (``RemoteLayerFenceInbox``); without it cmux
    /// resizes the pane without fences. (An earlier draft named an inbox for fences without deadlines `fenceService`:
    /// cmux sends that one nothing.)
    public struct Ready: Codable, Equatable, Sendable {
        public var version: Int
        public var pid: Int32
        public var name: String
        public var fenceInbox: String?
        public init(version: Int = remoteLayerProtocolVersion, pid: Int32, name: String, fenceInbox: String? = nil) {
            self.version = version
            self.pid = pid
            self.name = name
            self.fenceInbox = fenceInbox
        }
    }

    /// The helper drew `geometry`: its view is `width` x `height` points in a commit already sent at `committed`
    /// (`DispatchTime` uptime nanoseconds), carrying `fence` when it had one in time. The view's top-left corner is at the
    /// top left of the helper's canvas, `canvasWidth` x `canvasHeight` points (its window, the root layer cmux shows),
    /// which stays the same size while the pane resizes: cmux pins the canvas's top left to the pane's, so a picture
    /// that has not caught up with the pane's size never moves, and the rest of the pane shows the canvas's background.
    /// Without a canvas, cmux places the picture from `width` and `height` (top left stays put).
    public struct Resized: Codable, Equatable, Sendable {
        public var width: Double
        public var height: Double
        public var fence: UInt64?
        public var canvasWidth: Double?
        public var canvasHeight: Double?
        public var committed: UInt64?
        public init(width: Double, height: Double, fence: UInt64? = nil, canvasWidth: Double? = nil, canvasHeight: Double? = nil,
                    committed: UInt64? = nil) {
            self.width = width
            self.height = height
            self.fence = fence
            self.canvasWidth = canvasWidth
            self.canvasHeight = canvasHeight
            self.committed = committed
        }
    }

    /// The helper let fence `fence` go without drawing it (it could not in time): cmux's frame held on it shows without
    /// the helper's, and cmux stops counting it as unanswered. One message per fence.
    public struct FenceReleased: Codable, Equatable, Sendable {
        public var fence: UInt64
        public init(fence: UInt64) { self.fence = fence }
    }

    /// The Core Animation context whose root layer cmux shows (`CAContext.contextId`); 0 shows nothing.
    public struct Context: Codable, Equatable, Sendable {
        public var id: UInt32
        public init(id: UInt32) { self.id = id }
    }

    /// Input up to and including `seq` was handled on the helper's main thread. cmux counts a helper that leaves input
    /// unacknowledged for seconds as not responding.
    public struct Ack: Codable, Equatable, Sendable {
        public var seq: UInt64
        public init(seq: UInt64) { self.seq = seq }
    }

    /// The pointer's look over the pane: a system cursor by `name` (``RemoteLayerCursorName``), or an image
    /// (`png` base64) with its hot spot in points.
    public struct Cursor: Codable, Equatable, Sendable {
        public var name: String
        public var png: String?
        public var hotX: Double
        public var hotY: Double
        public init(name: String, png: String? = nil, hotX: Double = 0, hotY: Double = 0) {
            self.name = name
            self.png = png
            self.hotX = hotX
            self.hotY = hotY
        }
    }

    /// Whether the helper's first responder takes text (then cmux runs the input method and sends ``TextInput``),
    /// whether it has marked text, and the caret's rect (points, top left) where the input method puts its window.
    public struct TextState: Codable, Equatable, Sendable {
        public var accepts: Bool
        public var hasMarkedText: Bool
        public var caretX: Double
        public var caretY: Double
        public var caretWidth: Double
        public var caretHeight: Double
        public init(accepts: Bool, hasMarkedText: Bool = false, caretX: Double = 0, caretY: Double = 0, caretWidth: Double = 0,
                    caretHeight: Double = 0) {
            self.accepts = accepts
            self.hasMarkedText = hasMarkedText
            self.caretX = caretX
            self.caretY = caretY
            self.caretWidth = caretWidth
            self.caretHeight = caretHeight
        }
    }

    /// The helper's answer to a drag message `seq`: the operation it takes (`NSDragOperation.rawValue`), and for a drop
    /// whether it accepted it.
    public struct DragReply: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var operation: UInt
        public var accepted: Bool
        public init(seq: UInt64, operation: UInt, accepted: Bool) {
            self.seq = seq
            self.operation = operation
            self.accepted = accepted
        }
    }

    /// One accessible element of the helper's view: `frame` in points from the view's top left, `parent` -1 at the top.
    public struct AccessibilityNode: Codable, Equatable, Sendable {
        public var id: Int
        public var parent: Int
        public var role: String
        public var subrole: String
        public var label: String
        public var value: String
        public var help: String
        public var x: Double
        public var y: Double
        public var width: Double
        public var height: Double
        public var enabled: Bool
        public var focused: Bool
        public var actions: [AccessibilityVerb]
        public init(id: Int, parent: Int, role: String, subrole: String = "", label: String = "", value: String = "", help: String = "",
                    x: Double, y: Double, width: Double, height: Double, enabled: Bool = true, focused: Bool = false,
                    actions: [AccessibilityVerb] = []) {
            self.id = id
            self.parent = parent
            self.role = role
            self.subrole = subrole
            self.label = label
            self.value = value
            self.help = help
            self.x = x
            self.y = y
            self.width = width
            self.height = height
            self.enabled = enabled
            self.focused = focused
            self.actions = actions
        }
    }

    /// The helper's accessibility tree, sent again whenever it changes. cmux mirrors it as the pane's children.
    public struct AccessibilityTree: Codable, Equatable, Sendable {
        public var nodes: [AccessibilityNode]
        public init(nodes: [AccessibilityNode]) { self.nodes = nodes }
    }

    /// The tab's title.
    public struct Title: Codable, Equatable, Sendable {
        public var text: String
        public init(text: String) { self.text = text }
    }

    /// The helper's view as a PNG (`png` base64, at `scale` pixels per point), answering ``SnapshotRequest`` `id`.
    public struct Picture: Codable, Equatable, Sendable {
        public var id: UInt64
        public var png: String
        public var scale: Double
        public init(id: UInt64, png: String, scale: Double) {
            self.id = id
            self.png = png
            self.scale = scale
        }
    }

    /// Something went wrong in the helper; cmux shows `message` and, when `fatal`, ends the helper.
    public struct ErrorReport: Codable, Equatable, Sendable {
        public var message: String
        public var fatal: Bool
        public init(message: String, fatal: Bool = false) {
            self.message = message
            self.fatal = fatal
        }
    }
}

/// The cursor names a helper may send in ``RemoteLayerMessage/Cursor``; cmux maps each to its `NSCursor`.
public enum RemoteLayerCursorName: String, CaseIterable, Sendable {
    case arrow, iBeam, pointingHand, openHand, closedHand, crosshair, resizeLeftRight, resizeUpDown
    case operationNotAllowed, dragCopy, dragLink, contextualMenu, iBeamVertical, disappearingItem, custom
}
