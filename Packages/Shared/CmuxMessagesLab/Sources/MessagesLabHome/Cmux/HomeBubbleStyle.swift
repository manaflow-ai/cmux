import AppKit
import CmuxHomeRender

/// Measured iMessage bubble geometry, metrics and fill colours from `MessagesLabHome` (`BubblePath`,
/// `Fixture`, `RowDraw`), exposed so surfaces outside the transcript (such as Meet Chief onboarding)
/// draw the exact same bubble outline, tail, corners, text metrics and outgoing blue as live messages.
public struct HomeBubbleStyle: Equatable {
    public let outgoing: Bool
    public let scale: CGFloat

    public init(outgoing: Bool, scale: CGFloat = 1) {
        self.outgoing = outgoing
        self.scale = scale
    }

    public static var padX: CGFloat { Fixture.bubblePadX }
    public static var padY: CGFloat { Fixture.bubblePadY }
    public static var radius: CGFloat { Fixture.bubbleRadius }
    public static var fontSize: CGFloat { Fixture.bodyFont.pointSize }
    public static var lineHeight: CGFloat { Fixture.lineHeight }
    public static var bodyKern: CGFloat { Fixture.bodyKern }
    public static var leftEdge: CGFloat { Fixture.leftEdge }
    public static var rightInset: CGFloat { Fixture.windowWidth - Fixture.rightEdge }
    public static var gradientHeight: CGFloat { Fixture.gradientHeight }
    /// Gap between consecutive bubbles of the same sender (`Layout.swift`).
    public static let groupBubbleGap: CGFloat = 3
    /// Gap between bubble groups on a sender change (`Layout.swift`).
    public static let senderChangeGap: CGFloat = 8

    /// How far the hanging tail extends below `body.maxY` at scale 1.
    public var tailDrop: CGFloat { Self.tailDrop(outgoing: outgoing) }

    /// How far the hanging tail extends below `body.maxY` at `scale`.
    public var scaledTailDrop: CGFloat { tailDrop * max(scale, 0.01) }

    /// How far the hanging tail extends below `body.maxY` at scale 1.
    public static func tailDrop(outgoing: Bool) -> CGFloat {
        max(0, BubblePath.tailPath(outgoing: outgoing).bounds.maxY)
    }

    /// The transcript's exact bubble outline (`BubblePath.make`) in flipped coordinates, scaled by `scale`.
    /// Uses exact half-circle caps on 1-line bubbles (`RowDraw.circularEnds`, midpoint 38 pt between 1- and
    /// 2-line heights so fractional zoom rounding keeps 1-line caps) and `UIKitRoundedRect` continuous corners
    /// on multi-line bubbles, with `BubblePath.tailPath(outgoing:)` hanging below the bottom corner inside the
    /// body's horizontal span.
    public func path(body: CGRect, tail: Bool) -> CGPath {
        guard body.width > 0, body.height > 0 else { return CGPath(rect: .zero, transform: nil) }
        let s = max(scale, 0.01)
        let unscaled = CGRect(origin: .zero, size: CGSize(width: body.width / s, height: body.height / s))
        let circularEnds = unscaled.height < Fixture.lineHeight * 1.5 + 2 * Fixture.bubblePadY
        let raw = BubblePath.make(body: unscaled, outgoing: outgoing, tail: tail, radius: Fixture.bubbleRadius,
                                  circularEnds: circularEnds).cgPath
        var xf = CGAffineTransform(translationX: body.minX, y: body.minY).scaledBy(x: s, y: s)
        return raw.copy(using: &xf) ?? raw
    }

    /// Convenience for callers without an instance.
    public static func path(body: CGRect, outgoing: Bool, tail: Bool, scale: CGFloat = 1) -> CGPath {
        HomeBubbleStyle(outgoing: outgoing, scale: scale).path(body: body, tail: tail)
    }

    /// The outgoing bubble's viewport-spanning gradient stops (Display P3 measured Messages blue when
    /// `measuredAccent` is true, else `palette.outgoingGradient`) and text colour.
    public static func outgoingGradient(palette: HomePalette, measuredAccent: Bool) -> (colors: [NSColor], stops: [NSNumber], text: NSColor) {
        if measuredAccent {
            let bg = palette.background
            let light = 0.2126 * bg.red + 0.7152 * bg.green + 0.0722 * bg.blue > 0.5
            let colors = Fixture.gradientStops.map { stop -> NSColor in
                light ? Fixture.lightGradientColor(stop.1, stop.2) : Fixture.p3(stop.1, stop.2, 247)
            }
            let stops = Fixture.gradientStops.map { NSNumber(value: Double($0.0 / 2082)) }
            return (colors, stops, .white)
        }
        let raw = palette.outgoingGradient
        let fallback = NSColor(cgColor: (raw.first?.color ?? palette.caret).cgColor) ?? Fixture.outgoing
        let colors = raw.count > 1 ? raw.map { NSColor(cgColor: $0.color.cgColor) ?? fallback } : [fallback, fallback]
        let stops = raw.count > 1 ? raw.map { NSNumber(value: Double($0.location)) } : [0, 1]
        let text = NSColor(cgColor: palette.outgoingText.cgColor) ?? .white
        return (colors, stops, text)
    }
}
