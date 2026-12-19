#if canImport(SwiftUI) && canImport(QuartzCore)
import SwiftUI

/// A style's rest frame in SwiftUI, for a still picture (`ImageRenderer`), with the layer's own
/// measures (``CmuxSpinnerLayer/geometry(style:side:)`` and ``CmuxSpinnerLayer/rest(style:)``).
struct CmuxSpinnerStill: View {
    let style: CmuxSpinnerStyle
    let side: CGFloat
    let ink: Color

    var body: some View {
        let g = CmuxSpinnerLayer.geometry(style: style, side: side)
        let rest = CmuxSpinnerLayer.rest(style: style)
        let stroke = StrokeStyle(lineWidth: g.line, lineCap: .round, lineJoin: .round)
        ZStack {
            switch style {
            case .classic:
                Circle().inset(by: g.line / 2).trim(from: 0, to: rest.end).stroke(ink, style: stroke)
            case .chevron:
                ChevronOutline(inset: g.line / 2).stroke(ink.opacity(CmuxSpinnerLayer.trackOpacity + 0.06), style: stroke)
                ChevronOutline(inset: g.line / 2).trim(from: 0, to: rest.end * 2).stroke(ink, style: stroke)
            case .dots:
                let gap: CGFloat = g.dot * CmuxSpinnerLayer.dotGapRatio
                HStack(spacing: gap) {
                    // visible-only: three dots, fixed
                    ForEach(0..<3, id: \.self) { i in
                        let clamped: Float = max(0, min(1, 1 + Float(i) * rest.alphaOffset))
                        let opacity = Double(rest.instanceOpacity * clamped)
                        Circle().fill(ink).frame(width: g.dot, height: g.dot)
                            .opacity(opacity)
                    }
                }
            case .spokes:
                let spokeHeight: CGFloat = side * CmuxSpinnerLayer.spokeLength
                let spokeOffset: CGFloat = -(side / 2 - spokeHeight / 2)
                let spokeCount = Double(CmuxSpinnerLayer.spokeCount)
                // visible-only: eight spokes, fixed
                ForEach(0..<CmuxSpinnerLayer.spokeCount, id: \.self) { i in
                    let angle: Double = -Double(i) * 360.0 / spokeCount
                    let clamped: Float = max(0, min(1, 1 + Float(i) * rest.alphaOffset))
                    let opacity = Double(rest.instanceOpacity * clamped)
                    // The head at the top, each next spoke a step counterclockwise and fainter.
                    Capsule().fill(ink)
                        .frame(width: g.line, height: spokeHeight)
                        .offset(y: spokeOffset)
                        .rotationEffect(.degrees(angle))
                        .opacity(opacity)
                }
            }
        }
        .frame(width: side, height: side)
    }
}

/// The chevron outline as a SwiftUI shape (the layer's path).
private struct ChevronOutline: Shape {
    let inset: CGFloat
    func path(in rect: CGRect) -> Path {
        #if os(macOS)
        // SwiftUI runs y-down on both platforms; the layer's macOS path is y-up, so flip it back.
        let flipped = CmuxSpinnerLayer.chevron(in: rect, inset: inset)
        var transform = CGAffineTransform(translationX: 0, y: rect.height).scaledBy(x: 1, y: -1)
        return Path(flipped.copy(using: &transform) ?? flipped)
        #else
        return Path(CmuxSpinnerLayer.chevron(in: rect, inset: inset))
        #endif
    }
}
#endif
