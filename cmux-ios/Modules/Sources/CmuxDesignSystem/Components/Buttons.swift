import SwiftUI

/// The app's capsule button.
///
/// - `primary`: a solid `accent` fill with `onAccent` text. One per screen.
/// - `secondary`: Liquid Glass, for the action beside or under a primary.
/// - `text`: plain label, for the quietest choice.
///
/// `large` fills the width at 52 pt; `inline` hugs its label at 40 pt. While `isLoading`, a
/// spinner replaces the label and the width stays, and taps do nothing. A disabled button
/// (`.disabled(true)`) draws on `fill` with `label3` text.
public struct CapsuleButton: View {
    public enum Kind: Sendable, CaseIterable { case primary, secondary, text }
    public enum Size: Sendable, CaseIterable { case large, inline }

    let title: String
    let symbol: String?
    let kind: Kind
    let size: Size
    let isLoading: Bool
    let action: @MainActor () -> Void

    public init(
        _ title: String,
        symbol: String? = nil,
        kind: Kind = .primary,
        size: Size = .large,
        isLoading: Bool = false,
        action: @escaping @MainActor () -> Void
    ) {
        self.title = title
        self.symbol = symbol
        self.kind = kind
        self.size = size
        self.isLoading = isLoading
        self.action = action
    }

    public var body: some View {
        Button {
            guard !isLoading else { return }
            action()
        } label: {
            HStack(spacing: Spacing.s) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
            }
            .opacity(isLoading ? 0 : 1)
            .overlay { if isLoading { Spinner(size: 18, tint: kind == .primary ? Palette.onAccent : Palette.label) } }
        }
        .buttonStyle(CapsuleButtonStyle(kind: kind, size: size))
        .accessibilityLabel(title)
        .accessibilityValue(isLoading ? "Loading" : "")
    }
}

/// The capsule look alone, for a `Button`, `Menu` or `NavigationLink` that brings its own label.
public struct CapsuleButtonStyle: ButtonStyle {
    let kind: CapsuleButton.Kind
    let size: CapsuleButton.Size

    public init(kind: CapsuleButton.Kind = .primary, size: CapsuleButton.Size = .large) {
        self.kind = kind
        self.size = size
    }

    public func makeBody(configuration: Configuration) -> some View {
        CapsuleBody(configuration: configuration, kind: kind, size: size)
    }

    private struct CapsuleBody: View {
        @Environment(\.isEnabled) private var isEnabled
        let configuration: ButtonStyleConfiguration
        let kind: CapsuleButton.Kind
        let size: CapsuleButton.Size

        var body: some View {
            let height = size == .large ? Sizing.ctaLarge : Sizing.ctaInline
            let label = configuration.label
                .font(Typeface.cta)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, Sizing.ctaInlinePadding)
                .frame(maxWidth: size == .large ? .infinity : nil, minHeight: height)
                .contentShape(.capsule)
            Group {
                switch kind {
                case .primary:
                    label
                        .foregroundStyle(isEnabled ? Palette.onAccent : Palette.label3)
                        .background(isEnabled ? Palette.accent : Palette.fill, in: .capsule)
                case .secondary:
                    label
                        .foregroundStyle(isEnabled ? Palette.label : Palette.label3)
                        .glassEffect(.regular.interactive(), in: .capsule)
                case .text:
                    label.foregroundStyle(isEnabled ? Palette.label : Palette.label3)
                }
            }
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .motion(Motion.snap, value: configuration.isPressed)
        }
    }
}

/// A 44 pt Liquid Glass circle with one symbol, for a control that floats over content outside a
/// toolbar. Inside a toolbar use a plain `Button`: the system gives toolbar items their glass.
public struct GlassCircleButton: View {
    let symbol: String
    let label: String
    let action: @MainActor () -> Void

    public init(symbol: String, label: String, action: @escaping @MainActor () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: Sizing.glassSymbol, weight: .regular))
                .foregroundStyle(Palette.label)
                .frame(width: Sizing.touch, height: Sizing.touch)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(label)
    }
}

/// A chip in a horizontal filter row: no fill when idle, `fillSelected` when selected.
public struct Chip: View {
    let title: String
    let isSelected: Bool
    let action: @MainActor () -> Void

    public init(_ title: String, isSelected: Bool, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.isSelected = isSelected
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Text(title)
                .font(Typeface.chip)
                .foregroundStyle(Palette.label)
                .padding(.horizontal, 14)
                .frame(minHeight: Sizing.chip)
                .background(isSelected ? AnyShapeStyle(Palette.fillSelected) : AnyShapeStyle(.clear), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .motion(Motion.snap, value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
