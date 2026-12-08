import CoreGraphics

/// Where the person's own app window goes when the walk ends. The walk runs on the display under the pointer;
/// a window that lived on another display (an external monitor) goes back there at its own frame, and is fitted
/// onto the walk's display only when its own display is gone. A window the walk took out of native full screen
/// goes back into it. (Review of #77124: exit fitted an existing person's window to the pointer's display, moving
/// and shrinking a window from an external monitor onto the laptop, the same class as Leo's lost window sizing:
/// "the onboarding had overwritten his previous background settings and window sizing".)
nonisolated enum ImmersiveWindowHome {
    /// `saved` as it was when its display (any of `displays`, AppKit screen frames, that it overlaps) is still
    /// connected; nil when none is, so the caller fits it onto the walk's display.
    static func frame(saved: CGRect, displays: [CGRect]) -> CGRect? {
        displays.contains { !$0.intersection(saved).isEmpty } ? saved : nil
    }

    /// The walk's window lock takes the window out of native full screen; exit puts it back when it was in full
    /// screen before the walk and is not now.
    static func reentersFullScreen(wasFullScreen: Bool?, isFullScreen: Bool) -> Bool {
        wasFullScreen == true && !isFullScreen
    }
}

/// The coachmark card's speech-bubble outline: a rounded rect with a centered caret on its top edge.
nonisolated enum CoachmarkBubblePath {
    static func path(in rect: CGRect, cornerRadius: CGFloat, caretWidth: CGFloat, caretHeight: CGFloat) -> CGPath {
        let r = min(cornerRadius, min(rect.width, rect.height - caretHeight) * 0.5)
        let top = rect.minY + caretHeight
        let midX = rect.midX
        let halfCaret = caretWidth * 0.5
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + r, y: top))
        path.addLine(to: CGPoint(x: midX - halfCaret, y: top))
        path.addLine(to: CGPoint(x: midX, y: rect.minY))
        path.addLine(to: CGPoint(x: midX + halfCaret, y: top))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: top))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: top + r), radius: r, startAngle: -.pi * 0.5, endAngle: 0, clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addArc(center: CGPoint(x: rect.maxX - r, y: rect.maxY - r), radius: r, startAngle: 0, endAngle: .pi * 0.5, clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addArc(center: CGPoint(x: rect.minX + r, y: rect.maxY - r), radius: r, startAngle: .pi * 0.5, endAngle: .pi, clockwise: false)
        path.addLine(to: CGPoint(x: rect.minX, y: top + r))
        path.addArc(center: CGPoint(x: rect.minX + r, y: top + r), radius: r, startAngle: .pi, endAngle: .pi * 1.5, clockwise: false)
        path.closeSubpath()
        return path
    }
}
