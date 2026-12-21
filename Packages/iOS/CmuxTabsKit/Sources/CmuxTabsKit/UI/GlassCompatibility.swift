#if os(iOS)
import SwiftUI

/// A small, package-local representation of the Liquid Glass styles used by
/// TabsKit. It keeps this independent package buildable on iOS 18.
struct CmuxTabsGlassStyle: Sendable {
    enum Kind: Sendable { case regular }
    let kind: Kind
    let isInteractive: Bool
    let tintColor: Color?

    static let regular = Self(kind: .regular, isInteractive: false, tintColor: nil)

    func interactive(_ enabled: Bool = true) -> Self {
        Self(kind: kind, isInteractive: enabled, tintColor: tintColor)
    }

    func tint(_ color: Color) -> Self {
        Self(kind: kind, isInteractive: isInteractive, tintColor: color)
    }
}

enum CmuxTabsScrollEdgeStyle: Sendable { case hard, soft }

extension View {
    @ViewBuilder
    func cmuxTabsScrollEdgeEffect(_ style: CmuxTabsScrollEdgeStyle, for edges: Edge.Set) -> some View {
        if #available(iOS 26, *) {
            self.scrollEdgeEffectStyle(style == .hard ? .hard : .soft, for: edges)
        } else {
            self
        }
    }

    @ViewBuilder
    func cmuxTabsGlassEffect<S: Shape>(_ style: CmuxTabsGlassStyle, in shape: S) -> some View {
        if #available(iOS 26, *) {
            if let tint = style.tintColor {
                self.glassEffect(style.isInteractive ? .regular.tint(tint).interactive() : .regular.tint(tint), in: shape)
            } else {
                self.glassEffect(style.isInteractive ? .regular.interactive() : .regular, in: shape)
            }
        } else {
            self
                .background(.thinMaterial, in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}
#endif

#if os(iOS)

extension View {
    @ViewBuilder
    func cmuxTabsSafeAreaBar<Content: View>(edge: VerticalEdge, spacing: CGFloat = 0, @ViewBuilder content: @escaping () -> Content) -> some View {
        if #available(iOS 26, *) {
            self.safeAreaBar(edge: edge, spacing: spacing) { content() }
        } else {
            self.overlay(alignment: edge == .top ? .top : .bottom, content: content)
        }
    }
}

@MainActor @ViewBuilder
func cmuxTabsGlassContainer<Content: View>(spacing: CGFloat, @ViewBuilder content: () -> Content) -> some View {
    if #available(iOS 26, *) {
        let renderedContent = AnyView(content())
        GlassEffectContainer(spacing: spacing) { renderedContent }
    } else {
        content()
    }
}

func cmuxTabsTopLeadingCorner(_ geometry: GeometryProxy) -> CGSize {
    if #available(iOS 26, *) {
        return geometry.containerCornerInsets.topLeading
    }
    return .zero
}

#endif
