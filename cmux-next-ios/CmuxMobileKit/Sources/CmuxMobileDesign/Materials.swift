#if os(iOS)
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The subset of Liquid Glass styles used by cmux. Keeping this type separate
/// from SwiftUI's iOS 26-only `Glass` lets the package compile for iOS 18.
public struct CmuxMobileGlassStyle: Sendable {
    fileprivate enum Kind: Sendable { case regular, identity }
    fileprivate let kind: Kind
    fileprivate let isInteractive: Bool
    fileprivate let tintColor: Color?

    public static let regular = Self(kind: .regular, isInteractive: false, tintColor: nil)
    public static let identity = Self(kind: .identity, isInteractive: false, tintColor: nil)

    public func interactive(_ enabled: Bool = true) -> Self {
        Self(kind: kind, isInteractive: enabled, tintColor: tintColor)
    }

    public func tint(_ color: Color) -> Self {
        Self(kind: kind, isInteractive: isInteractive, tintColor: color)
    }
}

@MainActor
package func cmuxMobileToolbarItem<Content: View>(placement: ToolbarItemPlacement, hidden: Bool, @ViewBuilder content: () -> Content) -> some ToolbarContent {
    MobileToolbarItem(placement: placement, hidden: hidden, content: content())
}

// Keep the availability branch inside a concrete type. Exposing the builder's
// opaque result to other modules breaks linking against the iOS 18 target.
private struct MobileToolbarItem<Content: View>: ToolbarContent {
    let placement: ToolbarItemPlacement
    let hidden: Bool
    let content: Content

    var body: some ToolbarContent {
        let item = ToolbarItem(placement: placement) { content }
        if #available(iOS 26, *) {
            item.sharedBackgroundVisibility(hidden ? .hidden : .automatic)
        } else {
            item
        }
    }
}

extension View {

    /// Navigation subtitles are a Liquid Glass-era enhancement. Older systems
    /// keep the same navigation content without the subtitle decoration.
    @ViewBuilder
    public func cmuxMobileNavigationSubtitle(_ subtitle: String?) -> some View {
        if #available(iOS 26, *), let subtitle {
            self.navigationSubtitle(subtitle)
        } else {
            self
        }
    }

    @ViewBuilder
    public func cmuxMobileGlassContainer<Content: View>(spacing: CGFloat = 0, @ViewBuilder content: @escaping () -> Content) -> some View {
        if #available(iOS 26, *) {
            let renderedContent = AnyView(content())
            GlassEffectContainer(spacing: spacing) { renderedContent }
        } else {
            content()
        }
    }

    @ViewBuilder
    public func cmuxMobileSafeAreaBar<Content: View>(edge: VerticalEdge, spacing: CGFloat = 0, @ViewBuilder content: @escaping () -> Content) -> some View {
        if #available(iOS 26, *) {
            self.safeAreaBar(edge: edge, spacing: spacing) { content() }
        } else {
            self.overlay(alignment: edge == .top ? .top : .bottom, content: content)
        }
    }

    /// Glass circle for floating controls outside toolbars (SPEC 2.4).
    public func cmuxMobileGlassCircle(interactive: Bool = true) -> some View {
        cmuxMobileGlassEffect(interactive ? .regular.interactive() : .regular, in: .circle)
    }

    /// Glass capsule for banners, toasts and secondary CTAs.
    public func cmuxMobileGlassCapsule(interactive: Bool = false) -> some View {
        cmuxMobileGlassEffect(interactive ? .regular.interactive() : .regular, in: .capsule)
    }

    /// The composer card: glass, radius 24, with a 1 pt `separator` stroke under
    /// Increase Contrast.
    public func cmuxMobileComposerGlass() -> some View {
        modifier(ComposerGlass())
    }

    /// An inset input field background: `surfaceRaised`, radius 14, at least
    /// 52 tall, growing with its text (Dynamic Type) so it never clips.
    public func cmuxMobileInputField() -> some View {
        padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(minHeight: theme.metrics.inputHeight)
            .background(theme.colors.surfaceRaised, in: .rect(cornerRadius: theme.metrics.inputRadius, style: .continuous))
    }
}

private struct ComposerGlass: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: theme.metrics.composerRadius, style: .continuous)
        content
            .cmuxMobileGlassEffect(.regular, in: shape)
            .overlay {
                if contrast == .increased {
                    shape.strokeBorder(theme.colors.separator, lineWidth: 1)
                }
            }
    }
}

public enum CmuxMobileScrollEdgeStyle: Sendable { case hard, soft }

extension View {
    /// Scroll edge effects are a visual enhancement on iOS 26. Earlier
    /// systems retain the same content and bar layout without the effect.
    @ViewBuilder
    public func cmuxMobileScrollEdgeEffect(_ style: CmuxMobileScrollEdgeStyle, for edges: Edge.Set) -> some View {
        if #available(iOS 26, *) {
            self.scrollEdgeEffectStyle(style == .hard ? .hard : .soft, for: edges)
        } else {
            self
        }
    }

    @ViewBuilder
    public func cmuxMobileScrollEdgeEffectHidden(_ hidden: Bool, for edges: Edge.Set) -> some View {
        if #available(iOS 26, *) {
            self.scrollEdgeEffectHidden(hidden, for: edges)
        } else {
            self
        }
    }

    /// Applies Liquid Glass on iOS 26 and a material card with a subtle rim on
    /// earlier supported systems. The call site keeps one visual definition,
    /// while the fallback avoids referencing unavailable SwiftUI symbols.
    /// Uses the native Liquid Glass button styles on iOS 26 and the app's
    /// pressed material style on iOS 18 and 19.
    @ViewBuilder
    public func cmuxMobileGlassButtonStyle(prominent: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if prominent {
                self.buttonStyle(.glassProminent)
            } else {
                self.buttonStyle(.glass)
            }
        } else {
            self.buttonStyle(.cmuxPressGlass)
        }
    }

    @ViewBuilder
    public func cmuxMobileGlassEffect<S: Shape>(_ style: CmuxMobileGlassStyle, in shape: S) -> some View {
        if #available(iOS 26, *) {
            if style.kind == .identity {
                self
            } else if let tint = style.tintColor {
                self.glassEffect(style.isInteractive ? .regular.tint(tint).interactive() : .regular.tint(tint), in: shape)
            } else {
                self.glassEffect(style.isInteractive ? .regular.interactive() : .regular, in: shape)
            }
        } else if style.kind == .identity {
            self
        } else {
            self
                .background(.thinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}

/// Code entry boxes driven by one invisible text field laid over them
/// (``CodeField``; SPEC 5.4, 5.6). Six letters and digits for email codes;
/// `groups: [4, 4]` with a dash for Mac pairing. The keyboard follows
/// ``CodeEntryCharacters/keyboard``; typed or autofilled text goes through
/// ``CodeEntryCharacters/normalized(_:length:)``, and a paste (a hold on the
/// boxes, Command-V, VoiceOver's Edit rotor) through
/// ``CodeEntryCharacters/pasted(_:into:length:)``.
public struct CodeBoxes: View {
    @Binding var text: String
    let groups: [Int]
    let characters: CodeEntryCharacters
    let contentType: UITextContentType?
    var boxSize: CGSize
    @State private var isFocused = false
    /// The boxes grow with the digits' text style.
    @ScaledMetric(relativeTo: .title2) private var scale: CGFloat = 1
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Creates code boxes.
    /// - Parameters:
    ///   - text: The code, normalized by `characters`.
    ///   - groups: Box counts per group, joined by a dash.
    ///   - characters: The accepted characters; also picks the keyboard. No
    ///     default, so each caller states what its code holds.
    ///   - contentType: `.oneTimeCode` so iOS offers the code from Mail or Messages.
    ///   - boxSize: The box size at the default text size.
    public init(text: Binding<String>, groups: [Int] = [6], characters: CodeEntryCharacters, contentType: UITextContentType? = .oneTimeCode, boxSize: CGSize = CmuxMobileTheme.standard.metrics.codeBoxSize) {
        _text = text
        self.groups = groups
        self.characters = characters
        self.contentType = contentType
        self.boxSize = boxSize
    }

    private var length: Int { groups.reduce(0, +) }

    /// The box size at this text size: taller with the digits; wider only at
    /// accessibility sizes (two rows), at most 100 pt so three still fit.
    private var scaledBox: CGSize {
        let factor = max(1, scale)
        let width = dynamicTypeSize.isAccessibilitySize ? min(boxSize.width * factor, 100) : boxSize.width
        return CGSize(width: width, height: boxSize.height * factor)
    }

    public var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize, groups.count == 1, length.isMultiple(of: 2) {
                // Accessibility sizes: two rows (three and three for a code).
                VStack(spacing: theme.metrics.codeBoxGap) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: theme.metrics.codeBoxGap) {
                            ForEach((row * length / 2)..<((row + 1) * length / 2), id: \.self) { index in
                                box(at: index)
                            }
                        }
                    }
                }
            } else {
                HStack(spacing: theme.metrics.codeBoxGap) {
                    ForEach(Array(groups.enumerated()), id: \.offset) { groupIndex, count in
                        if groupIndex > 0 {
                            Text(verbatim: "-").font(theme.type.body).foregroundStyle(theme.colors.label3)
                        }
                        let start = groups.prefix(groupIndex).reduce(0, +)
                        ForEach(start..<(start + count), id: \.self) { index in
                            box(at: index)
                        }
                    }
                }
            }
        }
        .accessibilityHidden(true)
        // The field over the boxes takes their touches: a tap focuses it, a hold
        // shows Paste. VoiceOver reads it as the "Code" text field, its value
        // the code the boxes show.
        .overlay {
            CodeField(text: $text, isFocused: $isFocused, characters: characters, length: length, contentType: contentType)
        }
    }

    private func box(at index: Int) -> some View {
        let characters = Array(text)
        let character = index < characters.count ? String(characters[index]) : ""
        let isCurrent = isFocused && index == min(characters.count, length - 1)
        return Text(character)
            .font(theme.type.codeDigit)
            .foregroundStyle(theme.colors.label)
            .frame(width: scaledBox.width, height: scaledBox.height)
            .background(theme.colors.surfaceRaised, in: .rect(cornerRadius: theme.metrics.codeBoxRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: theme.metrics.codeBoxRadius, style: .continuous)
                    .strokeBorder(theme.colors.label, lineWidth: isCurrent ? 2 : 0)
            }
            .animation(theme.motion.snap.animation.unlessReduceMotion, value: isCurrent)
    }
}
#endif
