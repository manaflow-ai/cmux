public import CoreGraphics
import Foundation

/// What a send in the agent chat must look like, frame by frame, from the tap on (Aziz,
/// 2026-12-11: "i want to see my message appear in the gui instantly and with the same animation
/// as chatgpt here").
///
/// A real Mac and an iPhone showed a send that broke every one of these on a phone with Reduce
/// Motion on (2026-12-12): the keyboard was gone in one frame, the older turns sat 210 pt lower for
/// two frames and were then replaced by a view that showed only "Working", the person's own
/// message faded in after it, and the send button was drawn under the composer's corner. The
/// rules, each counted per drawn frame for a second after the tap:
///
/// - The person's message is on screen no later than the turn's "Working" line (`workingFirst`).
/// - The transcript of a chat that had turns is never empty: the message, a turn's rows or their
///   picture is drawn in every frame (`blank`).
/// - The send button (or the stop button it turns into) is drawn inside the composer (`buttonOutside`),
///   at its trailing end (`buttonAway`): the same Mac and iPhone with Reduce Motion off drew the stop
///   circle at the composer's leading edge, over the placeholder, and moved it across for 200 ms.
/// - The older turns glide: no frame moves them by more than a spring's fastest frame (`olderJumps`).
/// - The keyboard goes down over its animation, not in one frame (`keyboardDrops`).
///
/// The DEBUG keyboard pin trace feeds it (`KeyboardPinTrace`); `ChatSendTransitionFramesUITests`
/// reads its counts.
public struct ChatSendTransitionMeter: Sendable {
    /// One drawn frame after a send, as the presentation layers have it.
    public struct Frame: Sendable {
        /// Seconds since the tap.
        public var time: Double
        /// The person's message is drawn: its flying copy, or its row, at an opacity one can see.
        public var messageShown: Bool
        /// The turn's "Working" line is drawn.
        public var workingShown: Bool
        /// Anything else of the transcript is drawn: an older turn's row, or the picture of them
        /// that scrolls or fades away.
        public var olderShown: Bool
        /// The send or stop button as drawn, window coordinates; nil when none is drawn.
        public var sendButton: CGRect?
        /// The composer's card as drawn, window coordinates; nil when none is drawn.
        public var composer: CGRect?
        /// Where an older turn's row is drawn (its top, window coordinates); nil when none of the
        /// rows the chat showed at the tap is on screen.
        public var olderRowY: CGFloat?
        /// Where the sent message is drawn (its text or row top, window coordinates).
        public var sentMessageY: CGFloat?
        /// The keyboard's top edge as drawn (the window's bottom edge with no keyboard).
        public var keyboardTop: CGFloat

        public init(time: Double, messageShown: Bool, workingShown: Bool, olderShown: Bool, sendButton: CGRect?,
                    composer: CGRect?, olderRowY: CGFloat?, sentMessageY: CGFloat? = nil, keyboardTop: CGFloat) {
            self.time = time
            self.messageShown = messageShown
            self.workingShown = workingShown
            self.olderShown = olderShown
            self.sendButton = sendButton
            self.composer = composer
            self.olderRowY = olderRowY
            self.sentMessageY = sentMessageY
            self.keyboardTop = keyboardTop
        }
    }

    /// How long after the tap frames are judged, seconds.
    public static let window: Double = 1.0
    /// How far outside the composer the button may be drawn, points (pixel rounding).
    public static let buttonTolerance: CGFloat = 1
    /// How far the button's trailing edge may be from the composer's, points: it rests 7 pt in, and
    /// the composer's side margins change by 12 pt while it collapses.
    public static let buttonTrailingGap: CGFloat = 24
    /// The share of the older turns' whole travel one 60 Hz frame may cover. The send's scroll is a
    /// critically damped spring (`ChatSendMotion.scrollResponse`): its fastest frame covers 13% of
    /// the way. A frame that covers a third or more is a jump.
    public static let olderStepShare: CGFloat = 0.3
    /// Steps under this many points are never jumps (a row settling by a few points).
    public static let olderStepFloor: CGFloat = 24
    /// The fastest the system's keyboard animation moves the keyboard is about 2,500 pt/s; a
    /// keyboard that covers 100 pt or more faster than this was not animated.
    public static let keyboardSpeed: CGFloat = 4000
    public static let keyboardStepFloor: CGFloat = 100

    /// Sends judged.
    public private(set) var sends = 0
    /// Frames judged.
    public private(set) var frames = 0
    public private(set) var workingFirst = 0
    public private(set) var blank = 0
    public private(set) var buttonOutside = 0
    /// Frames in which the button was drawn away from the composer's trailing end.
    public private(set) var buttonAway = 0
    public private(set) var keyboardDrops = 0
    /// Frames in which a send button and a composer were both read (0: the button's rule judged nothing).
    public private(set) var buttonFrames = 0
    /// Frames in which the keyboard moved: one that goes down over its animation moves in many.
    public private(set) var keyboardMoves = 0
    /// The latest failing frames, `<send>:<rule>@<seconds after the tap>`.
    public private(set) var log: [String] = []

    /// Frames in which the older turns moved further than a spring's frame would move them, over
    /// every send judged so far.
    public var olderJumps: Int { finishedOlderJumps + Self.jumps(in: olderSteps).count }
    /// Frames in which the sent message moved by a visible discontinuity. The flight itself is
    /// allowed to move quickly, but an inset handoff must never move it by a whole bubble in one
    /// frame.
    public var sentJumps: Int { finishedSentJumps + Self.sentJumps(in: sentSteps).count }

    private var hadTurns = false
    private var last: Frame?
    /// The older turns' moves in the send being judged: (seconds after the tap, points, frames' worth of time).
    private var olderSteps: [(time: Double, step: CGFloat, frames: CGFloat)] = []
    private var finishedOlderJumps = 0
    /// Signed sent-message moves. Negative is the normal upward flight, positive is a move back
    /// down toward the composer. Keeping the sign lets the jump rule distinguish the inset race
    /// from a fast first frame of an otherwise smooth flight.
    private var sentSteps: [(time: Double, step: CGFloat, frames: CGFloat)] = []
    private var finishedSentJumps = 0

    public init() {}

    /// A message was sent. `hadTurns`: the chat showed turns before it (an empty chat's first
    /// message has nothing that could go blank).
    public mutating func begin(hadTurns: Bool) {
        finishSend()
        sends += 1
        self.hadTurns = hadTurns
        last = nil
        olderSteps = []
        sentSteps = []
    }

    /// One drawn frame of the send that began last. Frames past `window` are not judged.
    public mutating func add(_ frame: Frame) {
        guard sends > 0, frame.time >= 0, frame.time <= Self.window else { return }
        frames += 1
        if frame.workingShown, !frame.messageShown {
            workingFirst += 1
            note("working", frame.time)
        }
        if hadTurns, !frame.messageShown, !frame.olderShown {
            blank += 1
            note("blank", frame.time)
        }
        if let button = frame.sendButton, let composer = frame.composer {
            buttonFrames += 1
            if !composer.insetBy(dx: -Self.buttonTolerance, dy: -Self.buttonTolerance).contains(button) {
                buttonOutside += 1
                note("button", frame.time)
            } else if composer.maxX - button.maxX > Self.buttonTrailingGap {
                buttonAway += 1
                note("away", frame.time)
            }
        }
        if let last {
            // A read after a stalled main thread spans several frames' motion.
            let interval = max(frame.time - last.time, 1.0 / 60)
            let spans = CGFloat(interval * 60)
            if let was = last.olderRowY, let now = frame.olderRowY, abs(now - was) > 0.01 {
                olderSteps.append((frame.time, abs(now - was), spans))
            }
            if let was = last.sentMessageY, let now = frame.sentMessageY, abs(now - was) > 0.01 {
                sentSteps.append((frame.time, now - was, spans))
            }
            let keyboardStep = abs(frame.keyboardTop - last.keyboardTop)
            if keyboardStep > 0.5 { keyboardMoves += 1 }
            if keyboardStep >= Self.keyboardStepFloor, keyboardStep / CGFloat(interval) > Self.keyboardSpeed {
                keyboardDrops += 1
                note("keyboard", frame.time)
            }
        }
        last = frame
    }

    /// The counts as the trace's probe carries them: `st=<sends> stf=<frames> stw=<working first>
    /// ste=<blank> stb=<button outside> stba=<button away from the trailing end> stbf=<frames with a button read> stj=<older jumps> stk=<keyboard drops>
    /// stkm=<frames the keyboard moved in> stsj=<sent-message jumps> stlog=<the latest>`.
    public var summary: String {
        var all = log
        all.append(contentsOf: Self.jumps(in: olderSteps).map { String(format: "%d:older@%.3f", sends, $0) })
        all.append(contentsOf: Self.sentJumps(in: sentSteps).map { String(format: "%d:sent@%.3f", sends, $0) })
        return "st=\(sends) stf=\(frames) stw=\(workingFirst) ste=\(blank) stb=\(buttonOutside) stba=\(buttonAway) stbf=\(buttonFrames) "
            + "stj=\(olderJumps) stk=\(keyboardDrops) stkm=\(keyboardMoves) stsj=\(sentJumps) stlog=" + (all.isEmpty ? "-" : all.suffix(12).joined(separator: ","))
    }

    private mutating func finishSend() {
        let jumps = Self.jumps(in: olderSteps)
        finishedOlderJumps += jumps.count
        for time in jumps { note("older", time) }
        olderSteps = []
        let sent = Self.sentJumps(in: sentSteps)
        finishedSentJumps += sent.count
        for time in sent { note("sent", time) }
        sentSteps = []
    }

    /// When the jumps among `steps` happened: a step is one when it covers more than
    /// `olderStepShare` of the whole travel for each 60 Hz frame it spans, and more than the floor.
    private static func jumps(in steps: [(time: Double, step: CGFloat, frames: CGFloat)]) -> [Double] {
        let travel = steps.reduce(0) { $0 + $1.step }
        return steps.filter { $0.step > max(olderStepFloor, olderStepShare * travel * $0.frames) }.map(\.time)
    }

    /// Sent-bubble jumps use a fixed perceptual floor because the intended flight has no known
    /// final travel once the real row takes over. The observed inset race is a large downward
    /// reversal after the copy has already started moving upward. A 24 pt step catches the
    /// 50+ pt handoff while ignoring a fast first frame of the upward flight.
    private static func sentJumps(in steps: [(time: Double, step: CGFloat, frames: CGFloat)]) -> [Double] {
        var hasRisen = false
        var jumps: [Double] = []
        for step in steps {
            if step.step < -0.01 { hasRisen = true }
            if hasRisen, step.step > max(24, 24 * step.frames) {
                jumps.append(step.time)
            }
        }
        return jumps
    }

    private mutating func note(_ rule: String, _ time: Double) {
        log.append(String(format: "%d:%@@%.3f", sends, rule, time))
        if log.count > 24 { log.removeFirst(log.count - 24) }
    }
}

#if canImport(UIKit)
public import UIKit

/// What a chat's transcript draws of the message sent last, read each frame by the DEBUG keyboard
/// pin trace for ``ChatSendTransitionMeter``.
public struct ChatSendTransitionReading: Sendable {
    /// Counts the chat's sends that start a turn: a new number is a new send.
    public var serial: Int
    /// When it was sent (`CACurrentMediaTime`).
    public var sentAt: Double
    /// The chat showed turns before it.
    public var hadTurns: Bool
    public var messageShown: Bool
    public var workingShown: Bool
    public var olderShown: Bool
    public var olderRowY: CGFloat?
    public var sentMessageY: CGFloat?

    public init(serial: Int, sentAt: Double, hadTurns: Bool, messageShown: Bool, workingShown: Bool,
                olderShown: Bool, olderRowY: CGFloat?, sentMessageY: CGFloat? = nil) {
        self.serial = serial
        self.sentAt = sentAt
        self.hadTurns = hadTurns
        self.messageShown = messageShown
        self.workingShown = workingShown
        self.olderShown = olderShown
        self.olderRowY = olderRowY
        self.sentMessageY = sentMessageY
    }
}

/// A chat surface whose sends ``ChatSendTransitionMeter`` judges.
@MainActor
public protocol ChatSendTransitionSource: AnyObject {
    /// The send that started a turn last, as drawn this frame in `window`; nil before the first.
    func chatSendTransition(in window: UIWindow) -> ChatSendTransitionReading?
}

/// Marks a view of the composer for the trace (the send button, the card): a clear view that takes
/// no touches, found by its identifier and read as drawn.
public struct ChatSendTransitionMark {
    public init() {}
    public static let sendButton = "chat.composer.mark.send"
    public static let card = "chat.composer.mark.card"
    /// The launch argument of the DEBUG keyboard pin trace: marks are made only under it.
    public static let isTraced = CommandLine.arguments.contains("-cmux-mobile-kbd-pin-trace")

    /// A view's opacity as drawn: its own and every ancestor's, presentation layers.
    @MainActor public static func drawnOpacity(of view: UIView) -> CGFloat {
        var opacity: CGFloat = 1
        var layer: CALayer? = view.layer
        while let current = layer {
            let drawn = current.presentation() ?? current
            if drawn.isHidden { return 0 }
            opacity *= CGFloat(drawn.opacity)
            layer = current.superlayer
        }
        return opacity
    }
}
#endif

#if canImport(SwiftUI) && canImport(UIKit)
public import SwiftUI

extension View {
    /// Marks this view for the DEBUG keyboard pin trace (``ChatSendTransitionMark``): its frame as
    /// drawn is read each frame of a send. Nothing in a release build, and nothing without the trace.
    public func chatSendTransitionMark(_ id: String) -> some View {
        #if DEBUG
        background { if ChatSendTransitionMark.isTraced { ChatSendTransitionMarkView(id: id) } }
        #else
        self
        #endif
    }
}

#if DEBUG
private struct ChatSendTransitionMarkView: UIViewRepresentable {
    let id: String

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.accessibilityIdentifier = id
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}
#endif
#endif
