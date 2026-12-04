import CoreGraphics
import Foundation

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

    /// The progress the workspace page's place shows: it rests at 0 on the workspace and off
    /// the trailing edge (`width`) on the list, so 1 at 0 and 0 at `width`.
    public static func progress(pageX x: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 1 }
        return min(max(1 - x / width, 0), 1)
    }
}

/// The timing a transition's own animation runs on, to fade the list's bar on the same curve in
/// the render server (`WorkspaceNavMorphMath.listBarFade`): the bar then leaves with the page even
/// on frames the app does not draw (a cold first open stalls its main thread for most of the push).
public enum WorkspaceNavMorphCurve: Equatable, Sendable {
    /// A spring from 0 to 1 (Core Animation's: initial velocity in distances per second).
    case spring(mass: Double, stiffness: Double, damping: Double, initialVelocity: Double)
    /// A cubic Bézier timing function through (0, 0), `c1`, `c2` and (1, 1).
    case bezier(c1: CGPoint, c2: CGPoint)
    /// The morph's own clock (`readProgress`): a critically damped spring settled by the end.
    case clock

    /// How far the transition is (0 to 1; a spring may pass 1) `time` seconds into an animation
    /// `duration` seconds long.
    public func progress(at time: Double, duration: Double) -> Double {
        let t = max(time, 0)
        switch self {
        case let .spring(mass, stiffness, damping, velocity):
            guard mass > 0, stiffness > 0 else { return 1 }
            let w0 = (stiffness / mass).squareRoot()
            let zeta = damping / (2 * (stiffness * mass).squareRoot())
            // What is left of the distance: 1 at the start, falling at `velocity`.
            let left: Double
            if zeta < 1 {
                let wd = w0 * (1 - zeta * zeta).squareRoot()
                left = exp(-zeta * w0 * t) * (cos(wd * t) + (zeta * w0 - velocity) / wd * sin(wd * t))
            } else if zeta == 1 {
                left = exp(-w0 * t) * (1 + (w0 - velocity) * t)
            } else {
                let root = (zeta * zeta - 1).squareRoot()
                let s1 = -w0 * (zeta - root), s2 = -w0 * (zeta + root)
                let c2 = (-velocity - s1) / (s2 - s1)
                left = (1 - c2) * exp(s1 * t) + c2 * exp(s2 * t)
            }
            return 1 - left
        case let .bezier(c1, c2):
            guard duration > 0 else { return 1 }
            let x = min(t / duration, 1)
            func axis(_ a: Double, _ b: Double, _ s: Double) -> Double {
                3 * (1 - s) * (1 - s) * s * a + 3 * (1 - s) * s * s * b + s * s * s
            }
            // The curve's parameter where its time is `x` (time only grows along it).
            var low = 0.0, high = 1.0
            for _ in 0..<32 {
                let mid = (low + high) / 2
                if axis(Double(c1.x), Double(c2.x), mid) < x { low = mid } else { high = mid }
            }
            return axis(Double(c1.y), Double(c2.y), (low + high) / 2)
        case .clock:
            guard duration > 0 else { return 1 }
            let x = min(t / duration, 1)
            let w = 7.0
            return min((1 - (1 + w * x) * exp(-w * x)) / (1 - (1 + w) * exp(-w)), 1)
        }
    }
}

extension WorkspaceNavMorphMath {
    /// How far ahead of the push the list's bar fades: two 60 Hz frames. The fade showed a frame
    /// or two behind the page (run3, 20261204T170543Z-94788, the warm push: at p 0.31 the bar
    /// showed 0.46, its opacity at p 0.15, and at p 0.52 still 0.06), so it stayed up over the
    /// morph's solid glass. Two frames ahead it is gone as the glass arrives, with a frame of
    /// slack; on a 350 ms push that starts its fade 33 ms early, which nobody sees.
    public static let listBarLead: Double = 2.0 / 60

    /// The list's bar across a push, as key frames on the transition's own curve: `samples` + 1
    /// evenly spaced times (0 to 1 of `duration`) with the bar's opacity at each, the same
    /// `listBarOpacity` the morph's glass fades in against, taken `lead` seconds ahead. The
    /// first key frame stays fully up: the bar is all there when the push starts.
    public static func listBarFade(curve: WorkspaceNavMorphCurve, duration: Double, reduceMotion: Bool,
                                   samples: Int = 40, lead: Double = listBarLead) -> [(time: Double, opacity: CGFloat)] {
        let count = max(samples, 2)
        return (0...count).map { step in
            let time = Double(step) / Double(count)
            guard step > 0 else { return (time, listBarOpacity(at: 0, reduceMotion: reduceMotion)) }
            let progress = curve.progress(at: time * duration + max(lead, 0), duration: duration)
            return (time, listBarOpacity(at: CGFloat(progress), reduceMotion: reduceMotion))
        }
    }
}

/// One push or pop between the list and a workspace as it showed, frame by frame: how far the
/// morph was and how much of the list's bar was still drawn (its effective on-screen opacity,
/// read from the presentation layers, not the value the morph asked for). The log and the DEBUG
/// probe (`workspaces.navmorph.probe`) report it, and `NavTransitionsUITests` checks the
/// hand-off from it: the 937676da recording showed the list's bar fully up over the morph for
/// the whole push, then gone at once with Back and Tabs popping in after it.
public struct WorkspaceNavMorphTrace: Equatable, Sendable {
    /// Where a frame's progress came from: the probe riding the transition, the page's own
    /// place, the finger of an interactive pop, or the transition's clock.
    public enum Source: String, Sendable, CaseIterable {
        case probe, page, finger, clock
    }

    public struct Frame: Equatable, Sendable {
        public var progress: CGFloat
        /// The list's bar on screen: 1 fully drawn, 0 gone.
        public var listBar: CGFloat
        public var source: Source
        /// Milliseconds from the transition's start (DEBUG detail).
        public var at: Int

        public init(progress: CGFloat, listBar: CGFloat, source: Source, at: Int = 0) {
            self.progress = progress
            self.listBar = listBar
            self.source = source
            self.at = at
        }
    }

    public var push: Bool
    public var frames: [Frame] = []
    /// Frames on which no source could say where the transition was.
    public var misses = 0
    public var finished = false
    public var cancelled = false
    /// DEBUG builds: what drew the list's bar halfway through, for the probe.
    public var note = ""
    /// DEBUG builds: what happened when, in ms from the start (`appear`, `alongside`, `done`, ...).
    public var events: [String] = []

    public init(push: Bool) {
        self.push = push
    }

    /// Past this the morph's glass is solid (`handOver`, with a frame's slack): the list's bar
    /// must be gone by then.
    static let solid: CGFloat = WorkspaceNavMorphMath.handOver + 0.1

    /// The frames strictly between the two ends: the ones the eye sees move.
    public var between: [Frame] { frames.filter { $0.progress > 0.02 && $0.progress < 0.98 } }

    /// The app went this long without drawing a frame while it ran: past this it stalled.
    static let stall = 100

    /// How the hand-off showed.
    public enum HandOff: String, Sendable {
        /// The morph followed the transition over several frames, and on none of them where its
        /// glass was solid was the list's bar still drawn.
        case ok
        /// The app itself stalled (no frame for `stall` ms or more: a cold first open builds the
        /// page and its glass), so it drew too few frames for a morph to show; on every one it
        /// drew, the list's bar was gone wherever the glass was solid. The bar rides the
        /// transition in the render server (`listBarFade`), so it leaves with the page anyway.
        case stalled
        /// The list's bar stayed up over solid glass, or the morph never followed.
        case missing
    }

    /// The longest the app went without a frame, from the transition's start, in ms.
    public var longestGap: Int {
        var last = 0
        var gap = 0
        for frame in frames {
            gap = max(gap, frame.at - last)
            last = frame.at
        }
        return gap
    }

    public var handOff: HandOff {
        let moving = between
        let stacked = frames.contains { $0.progress >= Self.solid && $0.listBar > 0.05 }
        let solid = frames.contains { $0.progress >= Self.solid }
        if !stacked, solid, moving.count >= 3, moving.contains(where: { $0.progress >= Self.solid }) { return .ok }
        if !stacked, solid, moving.count < 3, longestGap >= Self.stall { return .stalled }
        return .missing
    }

    /// The hand-off showed over several frames (`HandOff.ok`).
    public var handOffShown: Bool { handOff == .ok }

    /// Every frame (`p/bar/source`) and event, for a failure message.
    public var detail: String {
        let shown = frames.map { "\($0.at):" + String(format: "%.2f/%.2f/", Double($0.progress), Double($0.listBar)) + String($0.source.rawValue.prefix(1)) }
        return "frames[" + shown.joined(separator: " ") + "] events[" + events.joined(separator: " ") + "]"
    }

    /// One line for the log and the probe, e.g.
    /// `push done frames=14 between=12 miss=1 gap=33 src=probe:14 bar@solid=0.00 bar@start=1.00 handoff=ok`.
    public var summary: String {
        let moving = between
        let sources = Source.allCases.compactMap { source -> String? in
            let n = frames.filter { $0.source == source }.count
            return n > 0 ? "\(source.rawValue):\(n)" : nil
        }.joined(separator: ",")
        let solidBar = moving.filter { $0.progress >= Self.solid }.map(\.listBar).max()
        let edge = push ? frames.first : frames.last
        func format(_ value: CGFloat?) -> String { value.map { String(format: "%.2f", Double($0)) } ?? "-" }
        let state = finished ? (cancelled ? "cancelled" : "done") : "running"
        return "\(push ? "push" : "pop") \(state) frames=\(frames.count) between=\(moving.count) miss=\(misses) "
            + "gap=\(longestGap) src=\(sources.isEmpty ? "-" : sources) bar@solid=\(format(solidBar)) bar@list=\(format(edge?.listBar)) "
            + "handoff=\(handOff.rawValue)" + (note.isEmpty ? "" : " note=\(note)")
    }
}
