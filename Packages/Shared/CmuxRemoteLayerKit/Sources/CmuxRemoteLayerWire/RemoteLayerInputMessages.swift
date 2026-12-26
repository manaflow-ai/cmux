import Foundation

extension RemoteLayerMessage {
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
        /// Later verbs: a node lists them in ``AccessibilityNode/moreActions``, and cmux sends one only to a node that does.
        case setValue, showMenu, scrollToVisible

        /// Whether every cmux knows it: an older one refuses a whole tree whose `actions` names any other.
        var isOriginal: Bool {
            switch self {
            case .press, .focus, .increment, .decrement: true
            case .setValue, .showMenu, .scrollToVisible: false
            }
        }
    }

    /// VoiceOver (or another assistive app) acted on node `id` of the helper's last ``AccessibilityTree``. `value` is
    /// the whole new text of a `setValue`.
    public struct AccessibilityAction: Codable, Equatable, Sendable {
        public var seq: UInt64
        public var id: Int
        public var verb: AccessibilityVerb
        public var value: String?
        public init(seq: UInt64, id: Int, verb: AccessibilityVerb, value: String? = nil) {
            self.seq = seq
            self.id = id
            self.verb = verb
            self.value = value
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
