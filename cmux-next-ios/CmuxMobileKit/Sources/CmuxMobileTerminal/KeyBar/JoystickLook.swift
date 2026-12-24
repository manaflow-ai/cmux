import CoreGraphics
import Foundation

/// How the key row's cursor joystick is drawn (`devswitch.terminal.knob`, Developer > Switches >
/// Cursor Knob Look). Aziz, 2026-12-17: the white dot in a glass circle "looks like a recording
/// button, make it look like a knob, perhaps arrows on the edge of the circle would help". Each
/// prototype changes only the drawing; the drag, its dead zone and its key repeat stay
/// `JoystickEngine`'s. A missing or unknown value is `shipped`: Bloom on touch, Aziz's pick of the
/// six (2026-12-17); the others stay behind the switch to compare.
public enum JoystickLook: String, CaseIterable, Sendable {
    /// The look before 2026-12-17: a 12 pt white dot in the glass circle.
    case dot
    /// Four chevrons on the rim around a smaller dot; the one the drag points to lights.
    case chevrons
    /// A dial: a raised cap with a notch, ticks around the rim; the notch turns to the drag and
    /// the ticks light by speed.
    case dial
    /// Grip ridges: a knurled ring around the dot, lit on the drag's side.
    case knurl
    /// A direction pad: a plus with arrowheads at its arms; the dragged arm lights.
    case dpad
    /// A thumbstick: a domed, dished cap that rides the finger to the rim.
    case stick
    /// At rest four faint points on the rim; a touch blooms them into arrows.
    case bloom

    public static let defaultsKey = "devswitch.terminal.knob"
    /// What a build without the switch draws (Release builds always).
    public static let shipped: JoystickLook = .bloom

    /// The look stored under `defaultsKey`, or `shipped`.
    public init(stored: String?) {
        self = stored.flatMap(Self.init(rawValue:)) ?? Self.shipped
    }

    public var title: String {
        switch self {
        case .dot: "Dot (before)"
        case .chevrons: "1 · Rim chevrons"
        case .dial: "2 · Dial notch"
        case .knurl: "3 · Grip ridges"
        case .dpad: "4 · Direction pad"
        case .stick: "5 · Thumbstick"
        case .bloom: "6 · Bloom on touch (shipped)"
        }
    }

    /// The thumb drawn above the key row while dragged, as a diameter; nil when the look moves
    /// nothing with the finger (the dial turns in place).
    public var floatingThumbDiameter: CGFloat? {
        switch self {
        case .dot, .bloom: 12
        case .chevrons, .knurl: 9
        case .dpad: 8
        case .stick: 18
        case .dial: nil
        }
    }

    /// The dragged thumb wears an arrow pointing the drag's way (the looks whose lit arrow is on
    /// the rim, under the thumb at the end of its travel).
    public var leadsWithArrow: Bool {
        switch self {
        case .chevrons, .dpad, .bloom: true
        case .dot, .dial, .knurl, .stick: false
        }
    }

    /// How lit a mark at `angle` (radians, 0 = right, clockwise as on screen) is while the drag
    /// points at `direction`: 1 on its own axis, fading to 0 a quarter turn away. Nil direction
    /// (resting or inside the dead zone) lights nothing.
    public static func emphasis(angle: Double, direction: JoystickHeading?) -> Double {
        guard let direction else { return 0 }
        var delta = abs(angle - direction.angle).truncatingRemainder(dividingBy: 2 * .pi)
        if delta > .pi { delta = 2 * .pi - delta }
        return max(0, 1 - delta / (.pi / 2))
    }
}

/// A joystick direction as an angle, on screen (y grows down), for the looks' marks.
public enum JoystickHeading: Sendable, Equatable, CaseIterable {
    case right, down, left, up

    public var angle: Double {
        switch self {
        case .right: 0
        case .down: .pi / 2
        case .left: .pi
        case .up: 3 * .pi / 2
        }
    }
}
