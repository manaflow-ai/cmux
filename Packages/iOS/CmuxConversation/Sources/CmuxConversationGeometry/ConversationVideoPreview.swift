#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// A video's play button in its transcript bubble, as Messages draws it.
///
/// Measured from a 3x recording of Messages (iOS 26, dark): a 34 pt disc
/// centered in the bubble (its center within 1 pt of the bubble's), flat
/// inside: the poster under it blurred away and a quarter white over that
/// (111, 115, 126 over a poster of 64, 70, 80), and a near-black rounded
/// triangle 13.7 pt wide and 15.3 pt tall whose box sits 1 pt right of the
/// disc's center. Messages draws no length in the bubble.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationVideoPreview {
    public static let discDiameter: CGFloat = 34
    public static let glyphSize = CGSize(width: 13.7, height: 15.3)
    public static let glyphOffset: CGFloat = 1
    public static let glyphCornerRadius: CGFloat = 1.4
    public static let glyphOpacity: CGFloat = 0.94
    /// White over the blurred poster inside the disc.
    public static let discTint: CGFloat = 0.25

    /// The part of a picture of `imageSize`, aspect-filling a tile of
    /// `tile`, that the disc's blur gathers: the disc widened by half its
    /// diameter on every side, in the picture's unit coordinates.
    public static func backdropUnitRect(tile: CGSize, imageSize: CGSize, scale: CGFloat = 1) -> CGRect {
        guard tile.width > 0, tile.height > 0, imageSize.width > 0, imageSize.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let fill = max(tile.width / imageSize.width, tile.height / imageSize.height)
        let gathered = discFrame(in: tile, scale: scale).insetBy(dx: -discDiameter * scale / 2, dy: -discDiameter * scale / 2)
        let origin = CGPoint(x: (imageSize.width - tile.width / fill) / 2, y: (imageSize.height - tile.height / fill) / 2)
        let rect = CGRect(x: (origin.x + gathered.minX / fill) / imageSize.width, y: (origin.y + gathered.minY / fill) / imageSize.height,
                          width: gathered.width / fill / imageSize.width, height: gathered.height / fill / imageSize.height)
        return rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// The disc's frame in a tile of `size` (the bubble without its tail).
    public static func discFrame(in size: CGSize, scale: CGFloat = 1) -> CGRect {
        let diameter = discDiameter * scale
        return CGRect(x: (size.width - diameter) / 2, y: (size.height - diameter) / 2, width: diameter, height: diameter)
    }

    /// The triangle's box inside a disc of `diameter`.
    public static func glyphFrame(inDisc diameter: CGFloat) -> CGRect {
        let scale = diameter / discDiameter
        let size = CGSize(width: glyphSize.width * scale, height: glyphSize.height * scale)
        return CGRect(x: (diameter - size.width) / 2 + glyphOffset * scale, y: (diameter - size.height) / 2, width: size.width, height: size.height)
    }

    /// A play triangle with rounded corners, pointing right, whose drawn
    /// extent is exactly `rect` (the measured size is of the rounded shape).
    public static func glyphPath(in rect: CGRect) -> CGPath {
        let radius = min(glyphCornerRadius * rect.width / glyphSize.width, rect.width / 4)
        let points = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.midY), CGPoint(x: rect.minX, y: rect.maxY)]
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addArc(tangent1End: points[0], tangent2End: points[1], radius: radius)
        path.addArc(tangent1End: points[1], tangent2End: points[2], radius: radius)
        path.addArc(tangent1End: points[2], tangent2End: points[0], radius: radius)
        path.closeSubpath()
        // Rounding pulls the corners in: stretch the shape back out to the box.
        let drawn = path.boundingBoxOfPath
        guard drawn.width > 0, drawn.height > 0 else { return path }
        var fit = CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / drawn.width, y: rect.height / drawn.height)
            .translatedBy(x: -drawn.minX, y: -drawn.minY)
        return path.copy(using: &fit) ?? path
    }
}

/// The video controls of the full-screen viewer, after Quick Look's (iOS 26):
/// a 90 pt play/pause button on the video's center between two 64 pt skip
/// buttons 117 pt to either side, and a 44 pt scrubber capsule 21 pt in from
/// the sides, 31 pt above the bottom controls.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationVideoViewerLayout {
    public static let playDiameter: CGFloat = 90
    public static let skipDiameter: CGFloat = 64
    public static let skipOffset: CGFloat = 117
    public static let scrubberHeight: CGFloat = 44
    public static let scrubberInset: CGFloat = 21
    public static let scrubberGap: CGFloat = 31
    public static let skipSeconds: Double = 10

    public static func playFrame(center: CGPoint) -> CGRect {
        CGRect(x: center.x - playDiameter / 2, y: center.y - playDiameter / 2, width: playDiameter, height: playDiameter)
    }

    /// `direction`: -1 back, 1 forward. A narrow screen pulls the buttons in.
    public static func skipFrame(center: CGPoint, direction: CGFloat, width: CGFloat, sides: ConversationSideInsets = .zero) -> CGRect {
        let room = max(0, min(center.x - sides.left, width - sides.right - center.x) - skipDiameter / 2 - 8)
        let offset = min(skipOffset, max(playDiameter / 2 + skipDiameter / 2 + 4, room))
        return CGRect(x: center.x + direction * offset - skipDiameter / 2, y: center.y - skipDiameter / 2, width: skipDiameter, height: skipDiameter)
    }

    /// Above the bottom controls, whose top is `controlsTop`.
    public static func scrubberFrame(width: CGFloat, controlsTop: CGFloat, sides: ConversationSideInsets = .zero) -> CGRect {
        let x = sides.left + scrubberInset
        return CGRect(x: x, y: controlsTop - scrubberGap - scrubberHeight, width: max(0, width - sides.right - scrubberInset - x), height: scrubberHeight)
    }

    /// "0:08", "1:02:05": whole seconds, never negative.
    public static func clock(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        let (hours, minutes, secs) = (total / 3600, total / 60 % 60, total % 60)
        let tail = (secs < 10 ? "0" : "") + String(secs)
        guard hours > 0 else { return String(minutes) + ":" + tail }
        return String(hours) + ":" + (minutes < 10 ? "0" : "") + String(minutes) + ":" + tail
    }

    /// Where a skip lands: inside the video.
    public static func skipTarget(from time: Double, by delta: Double, duration: Double) -> Double {
        let end = duration.isFinite && duration > 0 ? duration : .greatestFiniteMagnitude
        return min(end, max(0, time + delta))
    }
}

/// The loading state of a photo or video tile whose picture is not there
/// yet: the tile's fill at its final size with a soft lighter band sweeping
/// across it.
///
/// The kind of effect is measured from a 60 fps recording of another chat
/// app's image placeholder (a band about half the tile wide, leaning 30
/// degrees, crossing at a steady speed in 0.67 s, 6% lighter than its dark
/// base); the colors and the pause between sweeps are ours.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationMediaShimmer {
    /// One sweep and the rest after it.
    public static let period: Double = 1.4
    public static let sweepDuration: Double = 0.7
    /// The band's full width (clear to clear) as a share of the tile's width.
    public static let bandWidth: CGFloat = 1.1
    /// How far the band leans from upright, its top ahead.
    public static let tilt: CGFloat = .pi / 6

    /// The band's extra opacity of white at its middle.
    public static func highlightOpacity(dark: Bool) -> CGFloat { dark ? 0.08 : 0.55 }

    /// The band layer's size for a tile: wide enough to fade to nothing at
    /// both edges, tall enough to cover the tile.
    public static func bandSize(tile: CGSize) -> CGSize {
        CGSize(width: max(1, tile.width * bandWidth), height: max(1, tile.height))
    }

    /// How far the lean moves the band's top and bottom edges sideways.
    public static func lean(tile: CGSize) -> CGFloat {
        tan(tilt) * tile.height / 2
    }

    /// The band's center x where a sweep starts (fully off the leading
    /// edge) and ends (fully off the trailing edge).
    public static func travel(tile: CGSize) -> ClosedRange<CGFloat> {
        let reach = bandSize(tile: tile).width / 2 + lean(tile: tile)
        return -reach...(tile.width + reach)
    }

    /// The band's center x at `t` seconds: a steady sweep, then it waits off
    /// the trailing edge until the next period.
    public static func bandCenter(at t: Double, tile: CGSize) -> CGFloat {
        let travel = travel(tile: tile)
        let phase = t - (t / period).rounded(.down) * period
        let p = CGFloat(min(1, max(0, phase / sweepDuration)))
        return travel.lowerBound + (travel.upperBound - travel.lowerBound) * p
    }

    /// The band's center x when it does not move (Reduce Motion): mid tile.
    public static func stillCenter(tile: CGSize) -> CGFloat { tile.width / 2 }

    /// What the tile's loading layer does.
    public enum State: Equatable, Sendable { case hidden, still, sweeping }

    /// Hidden once the picture is there or the load failed; sweeping only on
    /// screen in an active app; still under Reduce Motion or off screen.
    public static func state(loading: Bool, onScreen: Bool, reduceMotion: Bool) -> State {
        guard loading else { return .hidden }
        return onScreen && !reduceMotion ? .sweeping : .still
    }
}
