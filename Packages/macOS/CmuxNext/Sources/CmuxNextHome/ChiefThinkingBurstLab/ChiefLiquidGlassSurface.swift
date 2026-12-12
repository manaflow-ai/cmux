import AppKit
import CmuxNextDesign
import SwiftUI

extension View {
    /// Liquid Glass behind the view (macOS 26), in a capsule or, with `cornerRadius`, a rounded
    /// rectangle. Before macOS 26 it is the frosted material with a hairline; under Reduce
    /// Transparency an opaque surface with a visible edge.
    func labGlass(cornerRadius: CGFloat? = nil, interactive: Bool = false) -> some View {
        modifier(LabGlassModifier(cornerRadius: cornerRadius, interactive: interactive))
    }
}

struct LabGlassModifier: ViewModifier {
    let cornerRadius: CGFloat?
    let interactive: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme

    private var shape: AnyShape {
        if let cornerRadius {
            AnyShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            AnyShape(Capsule(style: .continuous))
        }
    }

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(shape.stroke(Color(nsColor: .separatorColor), lineWidth: 1).allowsHitTesting(false))
        } else if !CmuxNextDesign.Glass.isLiquidGlassAvailable {
            frosted(content)
        } else if #available(macOS 26.0, *) {
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            frosted(content)
        }
    }

    private func frosted(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: shape)
            .overlay(shape.stroke(LabPalette.hairline(for: colorScheme), lineWidth: 0.5).allowsHitTesting(false))
    }
}
