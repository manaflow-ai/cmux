#if os(iOS)
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Size of a CTA capsule (SPEC 4.1).
public struct CmuxMobileCapsuleSize: Sendable, Hashable {
    public let height: CGFloat
    public let fullWidth: Bool

    /// 52 pt, full width.
    public static let large = CmuxMobileCapsuleSize(height: 52, fullWidth: true)
    /// 40 pt, hugging its label with 20 pt padding.
    public static let inline = CmuxMobileCapsuleSize(height: 40, fullWidth: false)
}

/// Solid neutral capsule (black in light, white in dark), whatever accent the person
/// picked: a call to action never takes the accent colour (Aziz 2026-11-12).
/// Pressed: 0.85 opacity and 0.98
/// scale; disabled: the same capsule at 40%; loading: spinner, width kept.
public struct PrimaryCapsule: View {
    let title: Text
    let systemImage: String?
    let size: CmuxMobileCapsuleSize
    let isLoading: Bool
    let action: () -> Void

    public init(_ title: LocalizedStringKey, systemImage: String? = nil, size: CmuxMobileCapsuleSize = .large, isLoading: Bool = false, action: @escaping () -> Void) {
        self.init(text: Text(title), systemImage: systemImage, size: size, isLoading: isLoading, action: action)
    }

    /// A title already resolved, as a package's own catalog gives it (`String(localized:bundle: .module)`):
    /// drawn as it is. A literal through the key initializer looks in the app's main bundle.
    @_disfavoredOverload
    public init<S: StringProtocol>(_ title: S, systemImage: String? = nil, size: CmuxMobileCapsuleSize = .large, isLoading: Bool = false, action: @escaping () -> Void) {
        self.init(text: Text(verbatim: String(title)), systemImage: systemImage, size: size, isLoading: isLoading, action: action)
    }

    private init(text: Text, systemImage: String?, size: CmuxMobileCapsuleSize, isLoading: Bool, action: @escaping () -> Void) {
        self.title = text
        self.systemImage = systemImage
        self.size = size
        self.isLoading = isLoading
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            CapsuleLabel(title: title, systemImage: systemImage, isLoading: isLoading, spinnerTint: theme.colors.neutralOnAccent.color)
        }
        .buttonStyle(CmuxMobileCapsuleStyle(size: size, kind: .primary))
        .allowsHitTesting(!isLoading)
    }
}

/// Glass capsule with `label` text.
public struct SecondaryCapsule: View {
    let title: Text
    let systemImage: String?
    let size: CmuxMobileCapsuleSize
    let action: () -> Void

    public init(_ title: LocalizedStringKey, systemImage: String? = nil, size: CmuxMobileCapsuleSize = .large, action: @escaping () -> Void) {
        self.init(text: Text(title), systemImage: systemImage, size: size, action: action)
    }

    /// A title already resolved (see ``PrimaryCapsule``), drawn as it is.
    @_disfavoredOverload
    public init<S: StringProtocol>(_ title: S, systemImage: String? = nil, size: CmuxMobileCapsuleSize = .large, action: @escaping () -> Void) {
        self.init(text: Text(verbatim: String(title)), systemImage: systemImage, size: size, action: action)
    }

    private init(text: Text, systemImage: String?, size: CmuxMobileCapsuleSize, action: @escaping () -> Void) {
        self.title = text
        self.systemImage = systemImage
        self.size = size
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            CapsuleLabel(title: title, systemImage: systemImage, isLoading: false, spinnerTint: theme.colors.label.color)
                .font(theme.type.cta)
                .foregroundStyle(theme.colors.label)
                .frame(maxWidth: size.fullWidth ? .infinity : nil)
                .padding(.horizontal, theme.metrics.ctaInlinePadding)
                .frame(height: size.height)
                .contentShape(.capsule)
        }
        .buttonStyle(.cmuxPressGlass)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

/// A plain text button in `label`, `cta` font.
public struct TextCTA: View {
    let title: Text
    let action: () -> Void

    public init(_ title: LocalizedStringKey, action: @escaping () -> Void) {
        self.title = Text(title)
        self.action = action
    }

    /// A title already resolved (see ``PrimaryCapsule``), drawn as it is.
    @_disfavoredOverload
    public init<S: StringProtocol>(_ title: S, action: @escaping () -> Void) {
        self.title = Text(verbatim: String(title))
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            title
                .font(theme.type.cta)
                .foregroundStyle(theme.colors.label)
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.cmuxPressFill)
    }
}

private struct CapsuleLabel: View {
    let title: Text
    let systemImage: String?
    let isLoading: Bool
    let spinnerTint: Color

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                if let systemImage { Image(systemName: systemImage) }
                title
            }
            .opacity(isLoading ? 0 : 1)
            if isLoading {
                CmuxSpinner(tint: spinnerTint, role: .button)
            }
        }
    }
}

/// The capsule button style shared by primary CTAs and the sign-in buttons.
public struct CmuxMobileCapsuleStyle: ButtonStyle {
    /// Fill treatment.
    public struct Kind: Sendable, Hashable {
        public let id: Int
        /// Neutral fill (`neutralAccent`), `neutralOnAccent` label.
        public static let primary = Kind(id: 0)
        /// `surface` fill in dark, `fill` in light, `label` text (sign-in providers).
        public static let provider = Kind(id: 1)
    }

    let size: CmuxMobileCapsuleSize
    let kind: Kind
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    public init(size: CmuxMobileCapsuleSize, kind: Kind) {
        self.size = size
        self.kind = kind
    }

    public func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .font(theme.type.cta)
            .foregroundStyle(foreground)
            .frame(maxWidth: size.fullWidth ? .infinity : nil)
            .multilineTextAlignment(.center)
            .padding(.horizontal, theme.metrics.ctaInlinePadding)
            // Grows with Dynamic Type instead of clipping its label.
            .padding(.vertical, size.fullWidth ? 12 : 8)
            .frame(minHeight: size.height)
            // Held: the pressed wash over the fill; the label never dims, shrinks or changes weight.
            .cmuxMobilePressFill(pressed, rest: background, in: Capsule())
            .contentShape(.capsule)
            // Disabled primary: the same capsule at 40%, still shaped.
            .opacity(kind == .primary && !isEnabled ? 0.4 : 1)
    }

    private var foreground: AnyShapeStyle {
        guard isEnabled || kind == .primary else { return AnyShapeStyle(theme.colors.label3) }
        return kind == .primary ? AnyShapeStyle(theme.colors.neutralOnAccent) : AnyShapeStyle(theme.colors.label)
    }

    private var background: AnyShapeStyle {
        if kind == .primary {
            return AnyShapeStyle(theme.colors.neutralAccent)
        }
        return colorScheme == .dark ? AnyShapeStyle(theme.colors.surface) : AnyShapeStyle(theme.colors.fill)
    }
}
#endif
