import Foundation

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
        /// The original verbs the element takes, and the later ones by name (nil: none; a name cmux does not know is
        /// skipped, where an unknown one in `actions` would refuse the tree). Read both with ``takes(_:)``.
        public private(set) var actions: [AccessibilityVerb]
        public private(set) var moreActions: [String]?
        /// The identifier the app gave the element (`accessibilityIdentifier`), nil for none.
        public var identifier: String?
        public init(id: Int, parent: Int, role: String, subrole: String = "", label: String = "", value: String = "", help: String = "",
                    x: Double, y: Double, width: Double, height: Double, enabled: Bool = true, focused: Bool = false,
                    actions: [AccessibilityVerb] = [], identifier: String? = nil) {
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
            self.actions = actions.filter(\.isOriginal)
            let more = actions.filter { !$0.isOriginal }.map(\.rawValue)
            moreActions = more.isEmpty ? nil : more
            self.identifier = identifier
        }

        /// Whether the element takes `verb`.
        public func takes(_ verb: AccessibilityVerb) -> Bool {
            verb.isOriginal ? actions.contains(verb) : moreActions?.contains(verb.rawValue) == true
        }

        /// Drops the verbs `keep` refuses.
        public mutating func keepOnly(_ keep: (AccessibilityVerb) -> Bool) {
            actions = actions.filter(keep)
            moreActions = moreActions?.filter { AccessibilityVerb(rawValue: $0).map(keep) == true }
        }

        /// Whether it is a password field, whose contents never leave the helper.
        public var isSecure: Bool { subrole == "AXSecureTextField" }
    }

    /// The helper's accessibility tree, sent again whenever it changes. cmux mirrors it as the pane's children.
    public struct AccessibilityTree: Codable, Equatable, Sendable {
        public var nodes: [AccessibilityNode]
        /// True when an id names one element for the connection's life and is never given to another. Nil from a helper
        /// whose ids are places in the tree (an older SDK): the same id can then be another control after a change.
        public var stableIDs: Bool?
        public init(nodes: [AccessibilityNode], stableIDs: Bool? = nil) {
            self.nodes = nodes
            self.stableIDs = stableIDs
        }
    }

    /// The count on the helper's tab and on its row in Settings > Helper Apps; 0 (or less) shows none. Pane-scoped:
    /// a version 2 helper sends it inside the tab's `surface.message`.
    public struct Badge: Codable, Equatable, Sendable {
        public var count: Int
        public init(count: Int) { self.count = count }
    }

    /// A notification the helper posts: `title` and `body`, as `cmux notify` takes them. Inside a version 2
    /// `surface.message` it is that tab's; sent bare by a version 2 helper, cmux puts it on the helper's first open tab.
    public struct Notify: Codable, Equatable, Sendable {
        public var title: String
        public var body: String
        public init(title: String, body: String = "") {
            self.title = title
            self.body = body
        }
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
