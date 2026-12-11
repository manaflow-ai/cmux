#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import QuartzCore
import UIKit

/// Shows the running turn's streaming answer at an even pace (`devswitch.chat.pace`).
///
/// Text arrives in uneven bursts (the network, the agent). The store keeps all of it as it
/// arrives; this stands between the store's turns and the rows the transcript builds
/// (`ChatTranscriptList.reload`), and hands the list the answer cut to what is shown so far.
/// Copy, Find, voice and everything else that reads the store see the whole text.
///
/// Only the answer growing at the end of the running turn is paced. History, replayed batches
/// and a held transcript pass `instant` and show in full; a turn that ended, or went on to a
/// tool call, has its answer's rest out within ``drain``, the items after it waiting until then.
@MainActor
final class ChatStreamPace {
    static let switchName = "chat.pace"
    /// How far behind the stream the shown text aims to be, in seconds.
    static let lag = 0.6
    /// The slowest reveal, in UTF-8 bytes a second: a pause in the stream ends with the last
    /// words out, not ever slower.
    static let minRate = 30.0
    /// The time the rate takes to follow a change in the backlog (an exponential approach).
    static let smoothing = 0.3
    /// A finished answer's rest is out within this.
    static let drain = 0.22
    /// More waiting than this shows at once.
    static let maxBacklog = 3000
    /// An answer first seen longer than this was already under way (a chat opened on it, a reader
    /// back from older history): it shows in full, and only its growth is paced.
    static let freshLimit = 400
    /// At most one reveal in this time (every second frame at 120 Hz).
    static let minStep = 1.0 / 70
    /// A run with no word break longer than this comes out by the character.
    nonisolated static let longWord = 24

    /// Developer builds pace unless the switch says `off`; every other build, and unit tests
    /// (which count reloads per chunk), show each chunk as it arrives.
    static var isOn: Bool {
        #if DEBUG
        if NSClassFromString("XCTestCase") != nil { return false }
        // A bench launch picks an arm without storing a switch in the simulator (`off` is what
        // every build but a developer's runs).
        if let benchPace { return benchPace != "off" }
        return UserDefaults.standard.string(forKey: DevSwitches.key(switchName)) != "off"
        #else
        return false
        #endif
    }

    /// Reduce Motion, as the transcript reads it. The scroll bench can run with motion on a simulator
    /// whose setting is on (`CMUX_MOBILE_CHAT_BENCH_MOTION=1`): the pace, the fades and the fold
    /// springs are what a phone runs.
    static var reducesMotion: Bool {
        #if DEBUG
        if benchMotion { return false }
        #endif
        return UIAccessibility.isReduceMotionEnabled
    }
    #if DEBUG
    private static let benchPace = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_PACE"]
    private static let benchMotion = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_MOTION"] == "1"
    #endif

    /// More of the answer is shown: the list builds its rows again.
    var onReveal: (() -> Void)?
    /// The turn whose answer trails the stream, or nil: the list lays its rows out as streaming.
    var trailingTurn: String? { tracked.flatMap { $0.shown < $0.received ? $0.turnID : nil } }

    private struct Tracked {
        var turnID: String
        var messageID: String
        /// UTF-8 bytes of `text` shown, at a character boundary.
        var shown: Int
        var received: Int
        /// The whole answer as last read from the store.
        var text: String
    }

    private var tracked: Tracked?
    #if DEBUG
    /// What the last `presentLast` let go behind a newer answer (the reload check's log).
    private(set) var lastRelease: String?
    #endif
    /// The shown prefix as a string, made once per reveal.
    private var prefix: (shown: Int, text: String)?
    private var token: FrameClock.Token?
    private var rate = ChatStreamPace.minRate
    /// Bytes earned and not yet shown (a word waits until it is all earned).
    private var credit = 0.0
    private var lastTick: CFTimeInterval = 0
    private var lastReveal: CFTimeInterval = 0
    /// When a finished answer's rest must be out.
    private var drainBy: CFTimeInterval?

    isolated deinit {
        if let token { FrameClock.shared.unsubscribe(token) }
    }

    /// `turns` as the transcript shows them now. `instant`: nothing trails (Reduce Motion, a
    /// replayed batch, history loading, the first reload, a held transcript).
    func present(_ turns: [AgentTurn], instant: Bool) -> [AgentTurn] {
        guard let shown = presentLast(turns.last, instant: instant) else { return turns }
        var out = turns
        out[out.count - 1] = shown
        return out
    }

    /// `present` for a caller that needs the newest turn alone (`last`): that turn as the
    /// transcript shows it now, or nil when it shows as it is.
    func presentLast(_ last: AgentTurn?, instant: Bool) -> AgentTurn? {
        #if DEBUG
        lastRelease = nil
        #endif
        let shown = pacedLast(last, instant: instant)
        #if DEBUG
        // An answer shown shorter than the reload before showed it: text that was on screen went away.
        if let turn = shown ?? last, case .message(let id, let text)? = turn.items.last {
            let bytes = text.utf8.count
            if let lastShown, lastShown.id == id, bytes < lastShown.bytes {
                ChatPerfSignal.count("chat.paceCutBack")
                ChatPerfSignal.count("chat.paceCutBackBytes", Double(lastShown.bytes - bytes))
            }
            lastShown = (id, bytes)
        }
        #endif
        return shown
    }

    #if DEBUG
    private var lastShown: (id: String, bytes: Int)?
    #endif

    /// `devswitch.chat.paceHandoff` at `paced` (`CMUX_MOBILE_CHAT_PACE_HANDOFF` says it for one DEBUG launch).
    static var handsOffPaced: Bool {
        #if DEBUG
        if let benchHandoff { return benchHandoff == "paced" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.paceHandoff")) == "paced"
    }
    #if DEBUG
    private static let benchHandoff = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_PACE_HANDOFF"]
    #endif

    private func pacedLast(_ last: AgentTurn?, instant: Bool) -> AgentTurn? {
        guard Self.isOn, let last else {
            reset()
            return nil
        }
        var index: Int?
        if let tracked, tracked.turnID == last.id {
            index = last.items.lastIndex { if case .message(let id, _) = $0 { id == tracked.messageID } else { false } }
        }
        if index == nil {
            // Nothing followed: the answer at the end of the running turn, if there is one.
            reset()
            guard last.status == .running, case .message(let id, let text)? = last.items.last else { return nil }
            let count = text.utf8.count
            tracked = Tracked(turnID: last.id, messageID: id, shown: instant || count > Self.freshLimit ? count : 0, received: count, text: text)
            index = last.items.count - 1
        }
        guard let index, var state = tracked, case .message(let id, let text) = last.items[index] else { return nil }
        state.received = text.utf8.count
        state.text = text
        if instant || state.received < state.shown || state.received - state.shown > Self.maxBacklog { state.shown = state.received }
        // A new answer's first word shows with its row, not a frame after it.
        if state.shown == 0 { state.shown = Self.advance(text, from: 0, budget: Self.longWord).shown }
        let isTail = last.status == .running && index == last.items.count - 1
        guard state.shown < state.received else {
            #if DEBUG
            // The answer is all out behind something newer and is let go. When the turn's last item is
            // another answer, a second call with the same turn starts that one: what it would show.
            if !isTail, last.status == .running, case .message(let nextID, let nextText)? = last.items.last {
                let count = nextText.utf8.count
                let fresh = instant || count > Self.freshLimit ? count : Self.advance(nextText, from: 0, budget: Self.longWord).shown
                ChatPerfSignal.count("chat.paceReleased")
                if fresh < count { ChatPerfSignal.count("chat.paceTwiceDiffers") }
                lastRelease = "let go \(id.suffix(12)) all \(state.received) out behind \(nextID.suffix(12)); asked again it shows \(fresh) of \(count)"
            }
            #endif
            // All of it is out: keep following an answer that can still grow.
            tracked = isTail ? state : nil
            drainBy = nil
            stop()
            if !isTail, Self.handsOffPaced, last.status == .running, case .message? = last.items.last {
                // The answer followed is all out and a newer one stands at the turn's end: that one is
                // followed from this reload on (its first word now; all of it when this reload shows all),
                // not shown whole now and from its first word at its next change. Once: it is the tail.
                #if DEBUG
                ChatPerfSignal.count("chat.paceHandoff")
                #endif
                return pacedLast(last, instant: instant)
            }
            return nil
        }
        tracked = state
        if isTail {
            drainBy = nil
        } else if drainBy == nil {
            drainBy = CACurrentMediaTime() + Self.drain
        }
        start()
        var turn = last
        turn.items[index] = .message(id: id, markdown: shownText(state))
        if !isTail {
            // What came after the answer (a tool call, the turn's end) shows once the answer is out.
            turn.items.removeSubrange((index + 1)...)
            turn.status = .running
        }
        return turn
    }

    private func shownText(_ state: Tracked) -> String {
        if let prefix, prefix.shown == state.shown { return prefix.text }
        let utf8 = state.text.utf8
        let text = String(state.text[..<utf8.index(utf8.startIndex, offsetBy: state.shown)])
        prefix = (state.shown, text)
        return text
    }

    private func reset() {
        tracked = nil
        prefix = nil
        drainBy = nil
        stop()
    }

    private func start() {
        guard token == nil else { return }
        // A stream that paused starts again from the slowest pace.
        if CACurrentMediaTime() - lastReveal > 0.5 { rate = Self.minRate }
        credit = 0
        lastTick = 0
        token = FrameClock.shared.subscribe { [weak self] tick in self?.tick(tick) }
    }

    private func stop() {
        guard let token else { return }
        FrameClock.shared.unsubscribe(token)
        self.token = nil
    }

    /// One frame: earns the bytes this frame's time is worth at the current rate, and shows the
    /// words they pay for.
    private func tick(_ tick: FrameClock.Tick) {
        guard var state = tracked, state.shown < state.received else {
            stop()
            return
        }
        let dt = lastTick == 0 ? tick.nominal : min(max(tick.timestamp - lastTick, 0), 0.05)
        lastTick = tick.timestamp
        let backlog = Double(state.received - state.shown)
        var all = false
        if let drainBy {
            let left = drainBy - tick.timestamp
            if left <= dt { all = true } else { credit += backlog * dt / left }
        } else {
            let target = max(Self.minRate, backlog / Self.lag)
            rate += (target - rate) * (1 - exp(-dt / Self.smoothing))
            credit += rate * dt
        }
        if !all {
            guard credit >= 1, tick.timestamp - lastReveal >= Self.minStep else { return }
            let step = Self.advance(state.text, from: state.shown, budget: Int(credit))
            guard step.shown > state.shown else { return }
            credit -= Double(step.shown - state.shown)
            state.shown = step.shown
        } else {
            state.shown = state.received
            credit = 0
        }
        lastReveal = tick.timestamp
        tracked = state
        onReveal?()
    }

    /// Where the shown text ends after up to `budget` more UTF-8 bytes of `text` past `from`: after
    /// the last whole word they cover, the text's end when they cover it, or, in a run with no break
    /// longer than ``longWord``, after the last character. Never inside a character.
    nonisolated static func advance(_ text: String, from: Int, budget: Int) -> (shown: Int, used: Int) {
        let utf8 = text.utf8
        var cursor = utf8.index(utf8.startIndex, offsetBy: from)
        var used = 0
        var wordEnd: Int?
        while cursor < text.endIndex {
            let character = text[cursor]
            let size = character.utf8.count
            if used + size > budget { break }
            used += size
            cursor = text.index(after: cursor)
            // After white space, and after a character of a script written without spaces.
            if character.isWhitespace || (character.unicodeScalars.first?.value ?? 0) >= 0x2E80 { wordEnd = used }
        }
        if cursor == text.endIndex { return (from + used, used) }
        if let wordEnd { return (from + wordEnd, wordEnd) }
        return used >= longWord ? (from + used, used) : (from, 0)
    }
}
#endif
