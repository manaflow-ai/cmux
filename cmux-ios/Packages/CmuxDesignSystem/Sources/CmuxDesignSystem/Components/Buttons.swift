import SwiftUI

/// How tall a capsule button is and whether it fills its row.
public struct CapsuleButtonSize: Sendable, Hashable {
    public let minHeight: CGFloat
    public let fillsWidth: Bool

    public init(minHeight: CGFloat, fillsWidth: Bool) {
        self.minHeight = minHeight
        self.fillsWidth = fillsWidth
    }

    /// 52 pt, full width: a screen's main action.
    public static let large = CapsuleButtonSize(minHeight: 52, fillsWidth: true)
    /// 50 pt, full width: the welcome's sign-in rows.
    public static let welcome = CapsuleButtonSize(minHeight: 50, fillsWidth: true)
    /// 40 pt, hugging its label: an action inside content.
    public static let inline = CapsuleButtonSize(minHeight: 40, fillsWidth: false)
}

/// What a capsule button is filled with.
public enum CapsuleButtonKind: Sendable, Hashable {
    /// The accent fill (black in light, white in dark) with `onAccent` text.
    case primary
    /// A tonal fill with `label` text: sign-in providers, secondary actions on a plain ground.
    case tonal
    /// Liquid Glass with `label` text: an action that floats over content.
    case glass
    /// The `danger` color on a tonal fill.
    case destructive
}

/// The capsule button style. Use it through `.buttonStyle(.capsule(.primary))` on any `Button`,
/// so a label, a `Menu` and a `ShareLink` all get the same shape.
///
/// Held: a wash over the fill; the label never dims or shrinks. Disabled: the same shape at 40%.
public struct CapsuleButtonStyle: ButtonStyle {
    let kind: CapsuleButtonKind
    let size: CapsuleButtonSize
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    public init(_ kind: CapsuleButtonKind, size: CapsuleButtonSize = .large) {
        self.kind = kind
        self.size = size
    }

    public func makeBody(configuration: Configuration) -> some View {
        let label = configuration.label
            .font(theme.type.callToAction)
            .foregroundStyle(foreground)
            .multilineTextAlignment(.center)
            .frame(maxWidth: size.fillsWidth ? .infinity : nil)
            .padding(.horizontal, theme.metrics.buttonInlinePadding)
            .padding(.vertical, size.fillsWidth ? 12 : 8)
            .frame(minHeight: size.minHeight)
            .contentShape(.capsule)
        Group {
            if kind == .glass {
                label.glassEffect(.regular.interactive(), in: .capsule)
            } else {
                label
                    .background(background, in: .capsule)
                    .overlay { Capsule().fill(theme.colors.fillPressed).opacity(configuration.isPressed ? 1 : 0) }
            }
        }
        .opacity(isEnabled ? 1 : 0.4)
        .animation(theme.motion.snap.animation, value: configuration.isPressed)
    }

    private var foreground: AnyShapeStyle {
        switch kind {
        case .primary: AnyShapeStyle(theme.colors.onAccent)
        case .tonal, .glass: AnyShapeStyle(theme.colors.label)
        case .destructive: AnyShapeStyle(theme.colors.dangerText)
        }
    }

    private var background: AnyShapeStyle {
        switch kind {
        case .primary: AnyShapeStyle(theme.colors.accent)
        case .tonal, .destructive: colorScheme == .dark ? AnyShapeStyle(theme.colors.surface) : AnyShapeStyle(theme.colors.fill)
        case .glass: AnyShapeStyle(.clear)
        }
    }
}

extension ButtonStyle where Self == CapsuleButtonStyle {
    /// A capsule button: `.buttonStyle(.capsule(.primary))`.
    public static func capsule(_ kind: CapsuleButtonKind, size: CapsuleButtonSize = .large) -> CapsuleButtonStyle {
        CapsuleButtonStyle(kind, size: size)
    }
}

/// A capsule button with a title, an optional symbol and a loading state that keeps its width.
public struct CapsuleButton: View {
    let title: LocalizedStringKey
    let systemImage: String?
    let kind: CapsuleButtonKind
    let size: CapsuleButtonSize
    let isLoading: Bool
    let action: () -> Void

    public init(
        _ title: LocalizedStringKey,
        systemImage: String? = nil,
        kind: CapsuleButtonKind = .primary,
        size: CapsuleButtonSize = .large,
        isLoading: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.kind = kind
        self.size = size
        self.isLoading = isLoading
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            ZStack {
                HStack(spacing: 8) {
                    if let systemImage { Image(systemName: systemImage) }
                    Text(title)
                }
                .opacity(isLoading ? 0 : 1)
                if isLoading { ProgressView() }
            }
        }
        .buttonStyle(.capsule(kind, size: size))
        .allowsHitTesting(!isLoading)
    }
}

/// A plain text button in `label`, at least 44 pt tall.
public struct TextButton: View {
    let title: LocalizedStringKey
    let role: ButtonRole?
    let action: () -> Void
    @Environment(\.theme) private var theme

    public init(_ title: LocalizedStringKey, role: ButtonRole? = nil, action: @escaping () -> Void) {
        self.title = title
        self.role = role
        self.action = action
    }

    public var body: some View {
        Button(role: role, action: action) {
            Text(title)
                .font(theme.type.callToAction)
                .foregroundStyle(role == .destructive ? AnyShapeStyle(theme.colors.dangerText) : AnyShapeStyle(theme.colors.label))
                .frame(minHeight: theme.metrics.minimumHitTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// A floating Liquid Glass circle with one symbol, for controls outside a toolbar.
/// Inside a toolbar use a plain `Button`: the system draws the glass.
public struct GlassCircleButton: View {
    let systemImage: String
    let label: LocalizedStringKey
    let size: CGFloat?
    let action: () -> Void
    @Environment(\.theme) private var theme

    public init(_ systemImage: String, label: LocalizedStringKey, size: CGFloat? = nil, action: @escaping () -> Void) {
        self.systemImage = systemImage
        self.label = label
        self.size = size
        self.action = action
    }

    public var body: some View {
        let side = size ?? theme.metrics.glassButton
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: side >= theme.metrics.floatingButton ? 22 : theme.metrics.glassSymbol, weight: .regular))
                .foregroundStyle(theme.colors.label)
                .frame(width: side, height: side)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .frame(minWidth: theme.metrics.minimumHitTarget, minHeight: theme.metrics.minimumHitTarget)
        .accessibilityLabel(label)
    }
}
