import SwiftUI

/// The app's capsule button.
///
/// - `primary`: a solid `accent` fill with `onAccent` text. One per screen. Neutral, always.
/// - `secondary`: Liquid Glass, for the action that floats beside or under a primary.
/// - `text`: a plain label in a 44 pt target, for the quietest choice. Its words stay `label`
///   when it is disabled; the caller dims the whole button (`Dimming.disabled`) where it should
///   read as unavailable.
/// - `tonal`: a `fillSelected` capsule with `label` text: Retry, and the second choice in a card.
/// - `destructive`: a `fillSelected` capsule with `danger` text.
///
/// `large` fills the width at 52 pt; `inline` hugs its label at 40 pt in a 44 pt target; `bar`
/// fills the width at 48 pt and may grow to a second line (a row of choices); `compact` fills
/// the width at 40 pt with tighter sides. While `isLoading`, a spinner replaces the label, the
/// width stays, and taps do nothing. While held, only the fill changes: the label never dims,
/// shrinks or changes weight. A disabled primary is the same capsule at 40%.
public struct CapsuleButton: View {
    public enum Kind: Sendable, CaseIterable { case primary, secondary, text, tonal, destructive }
    public enum Size: Sendable, CaseIterable { case large, inline, bar, compact }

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
            ZStack {
                HStack(spacing: Spacing.s) {
                    if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                    Text(title)
                }
                .opacity(isLoading ? 0 : 1)
                if isLoading {
                    Spinner(tint: kind == .primary ? Palette.onAccent : Palette.label)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(CapsuleButtonStyle(kind: kind, size: size))
        // The loading capsule keeps its colors (not `.disabled`, which would swap them).
        .allowsHitTesting(!isLoading)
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

    /// A size's height.
    public nonisolated static func height(_ size: CapsuleButton.Size) -> CGFloat {
        switch size {
        case .large: Sizing.ctaLarge
        case .bar: Sizing.ctaBar
        case .inline, .compact: Sizing.ctaInline
        }
    }

    private struct CapsuleBody: View {
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize
        let configuration: ButtonStyleConfiguration
        let kind: CapsuleButton.Kind
        let size: CapsuleButton.Size

        private var height: CGFloat { CapsuleButtonStyle.height(size) }
        private var fillsWidth: Bool { size != .inline }

        var body: some View {
            switch kind {
            case .secondary: glass
            case .text: text
            case .primary where size == .large || size == .inline: solid
            case .primary, .tonal, .destructive: tonal
            }
        }

        /// The solid neutral capsule: it grows with Dynamic Type instead of clipping its label.
        private var solid: some View {
            configuration.label
                .font(Typeface.cta)
                .foregroundStyle(Palette.onAccent)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
                .multilineTextAlignment(.center)
                .padding(.horizontal, Sizing.ctaInlinePadding)
                .padding(.vertical, fillsWidth ? Spacing.m : Spacing.s)
                .frame(minHeight: height)
                .pressWash(configuration.isPressed, rest: AnyShapeStyle(Palette.accent), in: Capsule())
                .contentShape(.capsule)
                // Disabled: the same capsule at 40%, still shaped.
                .opacity(isEnabled ? 1 : Dimming.disabled)
        }

        /// The filled gray capsule (and the primary in the bar and compact sizes).
        private var tonal: some View {
            let grows = size == .bar || dynamicTypeSize.isAccessibilitySize
            return configuration.label
                .font(Typeface.cta)
                .lineLimit(1)
                .padding(.horizontal, size == .compact ? Sizing.ctaCompactPadding : Sizing.ctaInlinePadding)
                // Bar buttons may wrap to a second line; at accessibility text sizes every
                // capsule grows with its title instead of clipping it.
                .padding(.vertical, grows ? 6 : 0)
                .frame(minHeight: height, maxHeight: grows ? nil : height)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
                .foregroundStyle(tonalInk)
                .pressWash(configuration.isPressed, rest: AnyShapeStyle(tonalFill), in: Capsule())
                // 40 pt capsules keep a 44 pt hit target: 2 pt of invisible margin above and below.
                .padding(.vertical, height < Sizing.touch ? (Sizing.touch - height) / 2 : 0)
                .contentShape(.rect)
        }

        private var tonalInk: ColorToken {
            guard isEnabled else { return Palette.label3 }
            return switch kind {
            case .primary: Palette.onAccent
            case .destructive: Palette.danger
            default: Palette.label
            }
        }

        private var tonalFill: ColorToken {
            guard isEnabled else { return Palette.fill }
            return kind == .primary ? Palette.accent : Palette.fillSelected
        }

        /// Liquid Glass: its own press response is the pressed look.
        private var glass: some View {
            configuration.label
                .font(Typeface.cta)
                .foregroundStyle(isEnabled ? Palette.label : Palette.label3)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
                .padding(.horizontal, Sizing.ctaInlinePadding)
                .frame(height: height)
                .contentShape(.capsule)
                .glassEffect(.regular.interactive(), in: .capsule)
        }

        /// A plain label: a 44 pt target and the rounded pressed wash.
        private var text: some View {
            configuration.label
                .font(Typeface.cta)
                .foregroundStyle(Palette.label)
                .frame(minHeight: Sizing.touch)
                .contentShape(.rect)
                .pressWash(configuration.isPressed, in: RoundedRectangle(cornerRadius: Radius.press, style: .continuous))
        }
    }
}

/// A Liquid Glass circle with one symbol, for a control that floats over content outside a
/// toolbar. Inside a toolbar use a plain `Button`: the system gives toolbar items their glass
/// (one circle for a lone item, one capsule around a group).
public struct GlassCircleButton: View {
    let symbol: String
    let label: String
    let size: CGFloat
    let symbolFont: Font?
    let action: @MainActor () -> Void

    public init(
        symbol: String,
        label: String,
        size: CGFloat = Sizing.touch,
        symbolFont: Font? = nil,
        action: @escaping @MainActor () -> Void
    ) {
        self.symbol = symbol
        self.label = label
        self.size = size
        self.symbolFont = symbolFont
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(symbolFont ?? .system(size: Sizing.glassSymbol, weight: .regular))
                .foregroundStyle(Palette.label)
                .frame(width: size, height: size)
                .contentShape(.circle)
        }
        .buttonStyle(.pressGlass)
        .glassEffect(.regular.interactive(), in: .circle)
        .frame(minWidth: Sizing.touch, minHeight: Sizing.touch)
        .accessibilityLabel(label)
    }
}

/// The 56 pt glass circle that floats over a list's bottom trailing corner for its one creating
/// action (New Task).
public struct FloatingActionButton: View {
    let symbol: String
    let label: String
    let action: @MainActor () -> Void

    public init(symbol: String = "plus", label: String, action: @escaping @MainActor () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title2.weight(.medium))
                .foregroundStyle(Palette.label)
                .frame(width: Sizing.floatingAction, height: Sizing.floatingAction)
                .contentShape(.circle)
        }
        .buttonStyle(.pressFillCircle)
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
                .padding(.horizontal, Sizing.chipPadding)
                .frame(minHeight: Sizing.chip)
                .pressBackground(isSelected ? AnyShapeStyle(Palette.fillSelected) : AnyShapeStyle(.clear), in: Capsule())
                .contentShape(.capsule)
        }
        .buttonStyle(.pressFillInLabel)
        .motion(Motion.snap, value: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A small action beside content (copy, share, more): a 16 pt `label2` symbol in a 44 pt target.
public struct IconAction: View {
    let symbol: String
    let label: String
    let action: @MainActor () -> Void

    public init(symbol: String, label: String, action: @escaping @MainActor () -> Void) {
        self.symbol = symbol
        self.label = label
        self.action = action
    }

    public var body: some View {
        Button(action: action) { IconActionLabel(symbol) }
            .buttonStyle(.pressFill)
            .accessibilityLabel(label)
    }
}

/// The glyph of an ``IconAction`` (also the label of a `ShareLink` or `Menu` in the same row):
/// 16 pt in a 44 pt target at the default text size, scaled with Dynamic Type like the text
/// around it.
public struct IconActionLabel: View {
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = Sizing.iconAction
    let symbol: String

    public init(_ symbol: String) {
        self.symbol = symbol
    }

    public var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .regular))
            .foregroundStyle(Palette.label2)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: max(Sizing.touch, size * 2), height: max(Sizing.touch, size * 2))
            .contentShape(.rect)
    }
}

/// The shared recovery action. Its work belongs to the visible control and is cancelled when it
/// leaves the screen; repeated taps cannot overlap a load.
///
/// `capsule` (the default) is the inline tonal capsule: 40 pt tall in a 44 pt target, always
/// wider than tall, so a short title like "Retry" never collapses into a circle. `inline` is a
/// plain semibold text action for a row, pill or banner that already draws its own background.
public struct RetryButton: View {
    public enum Style: Sendable, Hashable {
        /// A standalone capsule (empty states, failure cards).
        case capsule
        /// Plain text inside a container that already has a background.
        case inline
    }

    /// The default title.
    public nonisolated static let defaultTitle = "Retry"

    let title: String
    let style: Style
    let action: @MainActor () async -> Void
    @State private var isRetrying = false
    @State private var taps = 0

    public init(_ title: String = RetryButton.defaultTitle, style: Style = .capsule, action: @escaping @MainActor () async -> Void) {
        self.title = title
        self.style = style
        self.action = action
    }

    public var body: some View {
        styled(Button {
            guard !isRetrying else { return }
            taps += 1
            isRetrying = true
        } label: {
            // The title keeps its place and width while loading; the spinner replaces it in
            // place, so the capsule never resizes and nothing around it moves.
            Text(title)
                .opacity(isRetrying ? 0 : 1)
                .overlay {
                    if isRetrying {
                        Spinner(.small, tint: Palette.label)
                            .transition(.opacity.combined(with: .scale(scale: 0.6)))
                            .accessibilityHidden(true)
                    }
                }
                .animation(Motion.snap.animation.unlessReduceMotion, value: isRetrying)
        })
        // Repeated taps cannot overlap a load; not `.disabled`, which would swap the colors.
        .allowsHitTesting(!isRetrying)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isRetrying ? .updatesFrequently : [])
        .haptic(.impact(weight: .light), trigger: taps)
        .task(id: isRetrying) {
            guard isRetrying else { return }
            await Self.run(action, holdingFor: Motion.retryMinimumSpin, on: ContinuousClock())
            isRetrying = false
        }
    }

    /// Runs `action`, then holds until `minimum` has passed since it started, so a fast answer
    /// reads as a load, not a flicker. A cancelled hold ends at once.
    public static func run<C: Clock<Duration>>(
        _ action: @MainActor () async -> Void,
        holdingFor minimum: Duration,
        on clock: C
    ) async {
        let started = clock.now
        await action()
        try? await clock.sleep(until: started.advanced(by: minimum), tolerance: nil)
    }

    @ViewBuilder
    private func styled(_ button: some View) -> some View {
        switch style {
        case .capsule:
            button.buttonStyle(CapsuleButtonStyle(kind: .tonal, size: .inline))
        case .inline:
            button
                .buttonStyle(.pressFill)
                .font(Typeface.meta.weight(.semibold))
                .foregroundStyle(Palette.label)
                .frame(minHeight: Sizing.touch)
                .contentShape(.rect)
        }
    }
}
