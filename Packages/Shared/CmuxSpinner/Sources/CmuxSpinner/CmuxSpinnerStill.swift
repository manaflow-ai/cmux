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
            case .arc:
                Circle().inset(by: g.line / 2).stroke(ink.opacity(CmuxSpinnerLayer.trackOpacity), style: stroke)
                // The layer's path is two laps from the top; the rest frame is the first `2 * end` of a lap.
                Circle().inset(by: g.line / 2).trim(from: 0, to: rest.end * 2).stroke(ink, style: stroke)
                    .rotationEffect(.degrees(-90))
            case .chevron:
                ChevronOutline(inset: g.line / 2).stroke(ink.opacity(CmuxSpinnerLayer.trackOpacity + 0.06), style: stroke)
                ChevronOutline(inset: g.line / 2).trim(from: 0, to: rest.end * 2).stroke(ink, style: stroke)
            case .dots:
                let gap = g.dot * CmuxSpinnerLayer.dotGapRatio
                HStack(spacing: gap) {
                    // visible-only: three dots, fixed
                    ForEach(0..<3, id: \.self) { i in
                        Circle().fill(ink).frame(width: g.dot, height: g.dot)
                            .opacity(Double(rest.instanceOpacity * max(0, min(1, 1 + Float(i) * rest.alphaOffset))))
                    }
                }
            case .spokes:
                // visible-only: eight spokes, fixed
                ForEach(0..<CmuxSpinnerLayer.spokeCount, id: \.self) { i in
                    // The head at the top, each next spoke a step counterclockwise and fainter.
                    Capsule().fill(ink)
                        .frame(width: g.line, height: side * CmuxSpinnerLayer.spokeLength)
                        .offset(y: -(side / 2 - side * CmuxSpinnerLayer.spokeLength / 2))
                        .rotationEffect(.degrees(-Double(i) * 360 / Double(CmuxSpinnerLayer.spokeCount)))
                        .opacity(Double(rest.instanceOpacity * max(0, min(1, 1 + Float(i) * rest.alphaOffset))))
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
