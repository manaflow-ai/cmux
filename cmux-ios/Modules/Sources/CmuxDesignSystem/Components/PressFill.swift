import SwiftUI

/// The one pressed look of a button: while it is held the label stays exactly as it is (no bold,
/// no other size, no scale, no dimming) and only the fill behind it changes.
///
/// SwiftUI's own `.plain`, `.borderless` and `.link` styles dim the label while it is held, so
/// the app's buttons take this style instead.
public struct PressFillStyle: ButtonStyle {
    /// The fill's shape: the label's own shape, so a circle or capsule never shows a square wash.
    public enum Shape: Sendable {
        /// A continuous rounded rectangle with the style's `cornerRadius` (the default).
        case rounded
        case circle
        case capsule
        /// No wash: the label is interactive Liquid Glass, whose own press response is the look.
        case glass
        /// The label draws its own fill with `.pressBackground(_:in:)` exactly where its shape is
        /// (a chip, a filled disc, a badge in a larger target); the style only says when it is held.
        case label
        /// No wash: the label is a line of bare text on the page, and a fill behind bare text
        /// would draw a gray box out of nothing.
        case line
    }

    /// The fill at rest; nil draws none.
    public var rest: ColorToken?
    /// The wash laid over `rest` while held; nil is `Palette.fillPressed`.
    public var pressed: ColorToken?
    /// The fill's corner, for the `.rounded` shape.
    public var cornerRadius: CGFloat
    /// The label takes the tint, not the primary label color.
    public var tinted: Bool
    public var shape: Shape

    public init(
        rest: ColorToken? = nil,
        pressed: ColorToken? = nil,
        cornerRadius: CGFloat = Radius.press,
        tinted: Bool = false,
        shape: Shape = .rounded
    ) {
        self.rest = rest
        self.pressed = pressed
        self.cornerRadius = cornerRadius
        self.tinted = tinted
        self.shape = shape
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            // A custom style's label takes the tint where nothing sets its color. A color set on
            // the button from outside still wins.
            .tint(tinted ? nil : Color.primary)
            .modifier(Wash(isPressed: configuration.isPressed, rest: rest, pressed: pressed, cornerRadius: cornerRadius, shape: shape))
            .environment(\.isPressFillPressed, configuration.isPressed)
    }

    private struct Wash: ViewModifier {
        let isPressed: Bool
        let rest: ColorToken?
        let pressed: ColorToken?
        let cornerRadius: CGFloat
        let shape: Shape

        func body(content: Content) -> some View {
            let rest = rest.map { AnyShapeStyle($0) }
            switch shape {
            case .rounded:
                content.pressWash(isPressed, rest: rest, pressed: pressed, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            case .circle:
                content.pressWash(isPressed, rest: rest, pressed: pressed, in: Circle())
            case .capsule:
                content.pressWash(isPressed, rest: rest, pressed: pressed, in: Capsule())
            case .glass, .label, .line:
                content.pressWash(false, rest: rest, pressed: pressed, in: Circle())
            }
        }
    }
}

extension EnvironmentValues {
    /// True while the ``PressFillStyle`` button around this view is held.
    @Entry public var isPressFillPressed: Bool = false
}

extension ButtonStyle where Self == PressFillStyle {
    /// No fill at rest, the pressed wash while held, the label unchanged.
    public static var pressFill: PressFillStyle { PressFillStyle() }
    /// `pressFill` with the label in the tint.
    public static var pressFillTinted: PressFillStyle { PressFillStyle(tinted: true) }
    /// `pressFill` for a circular label: the wash is a circle the size of the label's frame.
    public static var pressFillCircle: PressFillStyle { PressFillStyle(shape: .circle) }
    /// `pressFill` for a capsule label: the wash is a capsule the size of the label's frame.
    public static var pressFillCapsule: PressFillStyle { PressFillStyle(shape: .capsule) }
    /// For an interactive Liquid Glass label: no wash (the glass's own press is the look).
    public static var pressGlass: PressFillStyle { PressFillStyle(shape: .glass) }
    /// The label draws the fill and its wash itself, with `.pressBackground(_:in:)`.
    public static var pressFillInLabel: PressFillStyle { PressFillStyle(shape: .label) }
    /// For a line of bare text on the page: no wash, the label unchanged.
    public static var pressLine: PressFillStyle { PressFillStyle(shape: .line) }
}

extension View {
    /// A button label's own fill under `.pressFillInLabel`: `rest` in `shape`, with the pressed
    /// wash over it while the button is held. Use it in place of `.background(rest, in: shape)`.
    public func pressBackground<S: Shape>(_ rest: some ShapeStyle, in shape: S) -> some View {
        modifier(PressBackground(rest: AnyShapeStyle(rest), shape: shape))
    }

    /// The pressed look for a style that sets its own font, ink and padding first: `rest` behind
    /// the label, with the pressed wash over it while `isPressed`. Nothing else changes.
    public func pressWash<S: Shape>(
        _ isPressed: Bool,
        rest: AnyShapeStyle? = nil,
        pressed: ColorToken? = nil,
        in shape: S
    ) -> some View {
        background {
            ZStack {
                if let rest { shape.fill(rest) }
                shape.fill(pressed ?? Palette.fillPressed).opacity(isPressed ? 1 : 0)
            }
        }
    }
}

private struct PressBackground<S: Shape>: ViewModifier {
    @Environment(\.isPressFillPressed) private var isPressed
    let rest: AnyShapeStyle
    let shape: S

    func body(content: Content) -> some View {
        content.pressWash(isPressed, rest: rest, in: shape)
    }
}
