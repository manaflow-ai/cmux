import CoreGraphics

/// The Workspaces list's bar becoming the workspace's across the push, and back across the pop
/// (I38, Aziz 2026-12-03: "we should keep the push navigation transition, but you should do
/// something similar to what the Reminders app did, where their toolbars morphed and the overall
/// navigation was seamless").
///
/// The page slides as every push does. The bar does not: the workspace's Back and Tabs circles
/// (TabsKit's, drawn by the workspace page) would ride in with the page from the right edge
/// while the list's bar stayed up over it until the push ended. Across the transition they are
/// drawn instead over the stack, where nothing moves: Back grows out of the list's Teams button
/// and Tabs out of its trailing group (Filter and New Workspace), each glass shape moving and
/// resizing into the circle while the list's bar fades out under it, the glyph clearing from a
/// blur, as Reminders' trailing group shrinks into one circle while its back circle fades in.
/// The pop runs it backwards, and the back swipe follows the finger.
///
/// Pure values here (the shapes for a progress); `WorkspaceNavMorphUI.swift` draws and drives them.
public struct WorkspaceNavMorphMath: Equatable, Sendable {
    /// A list button's frame on screen (nil: not found; the circle then grows in place).
    public var from: CGRect?
    /// The workspace circle's frame on screen.
    public var to: CGRect
    public var reduceMotion: Bool

    public init(from: CGRect?, to: CGRect, reduceMotion: Bool) {
        self.from = from
        self.to = to
        self.reduceMotion = reduceMotion
    }

    /// One frame of the morph.
    public struct Shape: Equatable, Sendable {
        public var frame: CGRect
        /// The glass shape's opacity.
        public var glass: Double
        /// The glyph's opacity and its blur radius.
        public var glyph: Double
        public var blur: CGFloat
    }

    /// The part of the transition over which the list's bar hands its glass to the morph: the
    /// bar fades out as the morph's glass fades in, on the same frames, so the two never stack.
    static let handOver: CGFloat = 0.3

    /// The shape at `progress`: 0 the list's bar, 1 the workspace's. Reduce Motion keeps the
    /// circle where it rests and only fades it in, after the list's bar has faded out.
    public func shape(at progress: CGFloat) -> Shape {
        let p = min(max(progress, 0), 1)
        if reduceMotion {
            let fade = Double(Self.smoothstep(0.4, 0.9, p))
            return Shape(frame: to, glass: fade, glyph: fade, blur: 0)
        }
        // The glass takes over from the list button under it (fading out on the same frames,
        // `listBarOpacity`); the glyph clears through the second half, as Reminders' circle
        // glyphs do.
        let glass = Double(Self.smoothstep(0, Self.handOver, p))
        let glyph = Self.smoothstep(0.35, 0.9, p)
        let frame: CGRect
        if let from {
            frame = Self.lerp(from, to, p)
        } else {
            // No list button to grow from: the circle grows in place.
            let scale = 0.7 + 0.3 * p
            frame = CGRect(x: to.midX - to.width * scale / 2, y: to.midY - to.height * scale / 2,
                           width: to.width * scale, height: to.height * scale)
        }
        return Shape(frame: frame, glass: glass, glyph: Double(glyph), blur: (1 - glyph) * 6)
    }

    /// The list's own bar (title, Teams, Filter and New Workspace) at `progress`: fully there on
    /// the list, gone by the time the morph's glass is solid. Reduce Motion: gone before the
    /// workspace's circles fade in.
    public static func listBarOpacity(at progress: CGFloat, reduceMotion: Bool) -> CGFloat {
        let p = min(max(progress, 0), 1)
        return reduceMotion ? 1 - smoothstep(0, 0.4, p) : 1 - smoothstep(0, handOver, p)
    }

    static func lerp(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        CGRect(x: a.minX + (b.minX - a.minX) * t, y: a.minY + (b.minY - a.minY) * t,
               width: a.width + (b.width - a.width) * t, height: a.height + (b.height - a.height) * t)
    }

    static func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
        let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    /// The progress a probe animated alongside the transition reads, from 0 (the list) to 1
    /// (the workspace): `x` is where it is now, `span` how far it travels.
    public static func progress(probeX x: CGFloat, span: CGFloat) -> CGFloat {
        guard span > 0 else { return 1 }
        return min(max(x / span, 0), 1)
    }
}
