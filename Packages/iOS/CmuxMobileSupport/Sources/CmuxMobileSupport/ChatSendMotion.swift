#if canImport(CoreGraphics)
public import CoreGraphics
#else
public import Foundation  // Linux: Foundation declares CGFloat, CGPoint, CGSize and CGRect
#endif
import Foundation

/// How a message the person sends leaves the composer and lands in the agent chat's transcript.
///
/// Aziz, 2026-12-11, with a 60 Hz recording of the ChatGPT iPhone app sending three messages: "I
/// want to see my message appear in the gui instantly and with the same animation as chatgpt here.
/// make sure the animation matches it perfectly in duration, curve, and everything." Before, a sent
/// message left the composer and the chat drew nothing until the Mac's record of it came back over
/// the link.
///
/// The numbers are measured from that recording, frame by frame (the message's text tracked by
/// template match in each of 60 frames a send, 1 px = 1/3 pt), and fitted; each fit's error is in
/// `reports/latency-20261211/instant-send.html` (cmuxterm-hq). The same on all three sends (the first
/// message of an empty chat, later ones, the keyboard up each time):
///
/// - The text leaves the field at once (the field is empty in the tap's own frame) and flies to
///   where the message rests, on screen: the top of the transcript's view, trailing side. It keeps
///   its size and its colour. Across, it follows `flightX` (0.29 s, most of the way in the first
///   0.1 s); up, `flightY` (0.51 s, starting 15 ms later, slow to start): so it leaves sideways and
///   arrives from below, on an arc. Each is one cubic Bezier easing fitted to all three sends at
///   once: within 0.43 pt RMS (2.2 pt at worst) across and 1.3 pt RMS (6.0 pt at worst, in the
///   flight's first frame) up. A spring fitted the way up worse (2.1 pt RMS, 8.4 pt at worst).
/// - Its bubble fades in around it while it flies: from 65 ms after the tap, `bubbleFade` over
///   0.36 s (within 0.8% of the recorded grey level, RMS). Nothing else of it fades or scales.
/// - The transcript scrolls so the message rests at the top, room for the answer under it, on a
///   critically damped spring of response 0.303 s (fitted within 0.12 pt RMS; `scrollResponse`).
///   The older turns leave over the top. The message's flight is on screen, not in the content: it
///   was the same curve with no scroll (the empty chat) as with 163 pt and 171 pt of it.
/// - The keyboard goes down in its own (system) animation, the composer riding it.
///
/// Reduce Motion: no flight and no scroll spring; the message is drawn where it rests and fades in
/// (`reducedFade`), as HIG Accessibility asks ("Replacing transitions in x-, y-, and z-axes with
/// fades").
public struct ChatSendMotion {
    public init() {}
    /// A cubic Bezier easing from (0, 0) to (1, 1) over `duration`, starting `delay` after the tap.
    public struct Easing: Sendable, Equatable {
        public var x1: Double, y1: Double, x2: Double, y2: Double
        public var duration: Double
        public var delay: Double

        public init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, duration: Double, delay: Double = 0) {
            self.x1 = x1
            self.y1 = y1
            self.x2 = x2
            self.y2 = y2
            self.duration = duration
            self.delay = delay
        }

        /// When it ends, seconds after the tap.
        public var end: Double { delay + duration }

        /// How far along it is `time` seconds after the tap: 0 before it starts, 1 once it ended.
        public func progress(at time: Double) -> Double {
            guard duration > 0 else { return time >= delay ? 1 : 0 }
            let u = min(max((time - delay) / duration, 0), 1)
            if u <= 0 { return 0 }
            if u >= 1 { return 1 }
            // The curve's parameter where its x is `u`: Newton's steps, then bisection where the
            // slope is flat.
            func x(_ s: Double) -> Double { ((1 - 3 * x2 + 3 * x1) * s + (3 * x2 - 6 * x1)) * s * s + 3 * x1 * s }
            func dx(_ s: Double) -> Double { (3 * (1 - 3 * x2 + 3 * x1) * s + 2 * (3 * x2 - 6 * x1)) * s + 3 * x1 }
            var s = u
            var solved = false
            for _ in 0..<8 {
                let error = x(s) - u
                if abs(error) < 1e-7 {
                    solved = true
                    break
                }
                let slope = dx(s)
                if abs(slope) < 1e-6 { break }
                s -= error / slope
            }
            if !solved || s < 0 || s > 1 {
                var low = 0.0, high = 1.0
                s = u
                for _ in 0..<40 {
                    if x(s) < u { low = s } else { high = s }
                    s = (low + high) / 2
                }
            }
            return ((1 - 3 * y2 + 3 * y1) * s + (3 * y2 - 6 * y1)) * s * s + 3 * y1 * s
        }
    }

    /// The message's move across the screen.
    public static let flightX = Easing(0.259, 1.086, 0.381, 0.969, duration: 0.290)
    /// The message's move up the screen.
    public static let flightY = Easing(0.271, 0.634, 0.083, 1.0, duration: 0.506, delay: 0.015)
    /// The bubble's fade in around the flying text.
    public static let bubbleFade = Easing(0.262, 0.784, 0.354, 0.913, duration: 0.360, delay: 0.065)
    /// The transcript's scroll to where the message rests: a critically damped spring's response,
    /// seconds (`ChatFollowChase.Mode.send`).
    public static let scrollResponse: Double = 0.303
    /// From the header to the resting message's top edge, points (ChatGPT's 13 pt under its bar).
    public static let restGap: CGFloat = 12
    /// When the flight is over, seconds after the tap: the real row takes the flying copy's place.
    public static let flightSeconds: Double = max(flightX.end, flightY.end, bubbleFade.end)
    /// Reduce Motion: the message fades in where it rests, over this long.
    public static let reducedFade: Double = 0.2

    /// Where the flying message is `time` seconds after the tap, from where its text was in the
    /// field (`start`) to where it rests (`end`); both are the text's top leading corner on screen.
    public static func position(at time: Double, from start: CGPoint, to end: CGPoint) -> CGPoint {
        let across = CGFloat(flightX.progress(at: time))
        let up = CGFloat(flightY.progress(at: time))
        return CGPoint(x: start.x + (end.x - start.x) * across, y: start.y + (end.y - start.y) * up)
    }

    /// The room kept under the newest turn so its message can rest `restGap` under the header.
    /// - Parameters:
    ///   - viewport: the transcript's height between the header and the bottom stack.
    ///   - turn: from the message's top edge to the end of the rows (the trailing gap included).
    public static func room(viewport: CGFloat, turn: CGFloat) -> CGFloat {
        max(0, viewport - restGap - turn)
    }
}
