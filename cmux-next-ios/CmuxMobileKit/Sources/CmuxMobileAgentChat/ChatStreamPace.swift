#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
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
    private static let benchMotion = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_MOTION"] == "1"
    #endif

    /// More of the answer is shown: the list builds its rows again.
    var onReveal: (() -> Void)?
    /// Parses the answer as it will show next and lays its last blocks out, off the main thread
    /// (`ChatNativeLayouts.warm`): it returns the parse to go on from and the seconds the work took.
    ///
    /// Used while showing more of the answer costs the main thread more than ``heavyCost``: an
    /// answer that ends in a 5,000-line code block, a 300-row table or a 100 KB paragraph lays
    /// that block out again for every stretch of text, 100 to 230 ms a time on a phone (Aziz's
    /// iPhone 16 Plus, 2026-12-07). The text then shows when its layout is made, in one step; what
    /// arrives in between shows with the next one. This holds in every build and with Reduce
    /// Motion on (it is not the even pace): only what `present` is told is `instant` skips it.
    var warm: (@MainActor (_ text: String, _ parse: MarkdownStreamParse) async -> (parse: MarkdownStreamParse, seconds: Double))?
    /// A reload that showed more of the answer and took the main thread longer than this (seconds)
    /// has the next ones laid out off it first.
    static let heavyCost = 0.006
    /// Off-thread work shorter than this: the next stretches are laid out as they show again.
    static let lightCost = 0.002
    /// An answer whose text after its last blank line is longer than this (UTF-8 bytes: a long
    /// table, list or paragraph) is taken for heavy before it is measured.
    static let heavyBlock = 6000
    /// Unit tests count a reload for each chunk, at once: nothing waits for a layout there.
    private static let gates = NSClassFromString("XCTestCase") == nil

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
    /// More of the answer is laid out off the main thread before it shows (``warm``).
    private var heavy = false
    /// A stretch is being laid out off the main thread: nothing more shows until it has.
    private var warming = false
    /// The last `present` showed more of the answer than the one before it (``took(_:)``).
    private var showedMore = false
    /// The parse the off-thread work goes on from, and the answer it is of.
    private var warmParse = MarkdownStreamParse()
    private var warmMessage: String?

    isolated deinit {
        if let token { FrameClock.shared.unsubscribe(token) }
    }

    /// `turns` as the transcript shows them now. `instant`: nothing trails and nothing waits (a
    /// replayed batch, the first reload, a held transcript). `unpaced`: the answer shows as it
    /// arrives, not at the even pace (a page of history loading; Reduce Motion is read here).
    func present(_ turns: [AgentTurn], instant: Bool, unpaced: Bool = false) -> [AgentTurn] {
        // The even pace: developer builds, with motion. Without it the answer shows as it arrives.
        let paced = Self.isOn && !Self.reducesMotion && !unpaced
        guard paced || Self.gates, let last = turns.last else {
            reset()
            return turns
        }
        var index: Int?
        if let tracked, tracked.turnID == last.id {
            index = last.items.lastIndex { if case .message(let id, _) = $0 { id == tracked.messageID } else { false } }
        }
        if index == nil {
            // Nothing followed: the answer at the end of the running turn, if there is one.
            reset()
            guard last.status == .running, case .message(let id, let text)? = last.items.last else { return turns }
            let count = text.utf8.count
            tracked = Tracked(turnID: last.id, messageID: id, shown: instant || !paced || count > Self.freshLimit ? count : 0, received: count, text: text)
            index = last.items.count - 1
            showedMore = true
        }
        guard let index, var state = tracked, case .message(let id, let text) = last.items[index] else { return turns }
        let before = state.shown
        state.received = text.utf8.count
        state.text = text
        // A last block this long is laid out off the main thread from its first stretch on.
        if !heavy, !instant, Self.gates, warm != nil, state.received - MarkdownScan.afterLastBlankLine(text) > Self.heavyBlock { heavy = true }
        if instant || state.received < state.shown {
            state.shown = state.received
        } else if !paced || state.received - state.shown > Self.maxBacklog {
            // All of it at once, laid out off the main thread first while that is heavy.
            if heavy, warm != nil, state.shown > 0 {
                if state.received > state.shown { reveal(state, upTo: state.received) }
            } else {
                state.shown = state.received
            }
        }
        // A new answer's first word shows with its row, not a frame after it.
        if state.shown == 0 { state.shown = Self.advance(text, from: 0, budget: Self.longWord).shown }
        if state.shown != before { showedMore = true }
        let isTail = last.status == .running && index == last.items.count - 1
        guard state.shown < state.received else {
            // All of it is out: keep following an answer that can still grow.
            tracked = isTail ? state : nil
            drainBy = nil
            stop()
            return turns
        }
        tracked = state
        if isTail {
            drainBy = nil
        } else if drainBy == nil {
            drainBy = CACurrentMediaTime() + Self.drain
        }
        if paced { start() } else { stop() }
        var turn = last
        turn.items[index] = .message(id: id, markdown: shownText(state))
        if !isTail {
            // What came after the answer (a tool call, the turn's end) shows once the answer is out.
            turn.items.removeSubrange((index + 1)...)
            turn.status = .running
        }
        var out = turns
        out[out.count - 1] = turn
        return out
    }

    /// What the reload that called `present` took (seconds): one that showed more of the answer
    /// and kept the main thread long has the next stretches laid out off it first.
    func took(_ seconds: Double) {
        guard showedMore else { return }
        showedMore = false
        if Self.gates, warm != nil, seconds > Self.heavyCost { heavy = true }
    }

    private func shownText(_ state: Tracked) -> String {
        if let prefix, prefix.shown == state.shown { return prefix.text }
        let utf8 = state.text.utf8
        let text = String(state.text[..<utf8.index(utf8.startIndex, offsetBy: state.shown)])
        prefix = (state.shown, text)
        return text
    }

    private func reset() {
        heavy = false
        showedMore = false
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
        // What this frame earned waits for the layout under way.
        if warming { return }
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
        if heavy, warm != nil {
            reveal(state, upTo: state.shown)
            return
        }
        tracked = state
        reveal()
    }

    /// Shows what `tracked` says.
    private func reveal() {
        ChatPerfSignal.count("chat.reveals")
        showedMore = true
        onReveal?()
    }

    /// Shows the answer up to `shown` (UTF-8 bytes of `state.text`) once its end is laid out off the
    /// main thread. One at a time: what a stretch under way leaves out shows with the next.
    private func reveal(_ state: Tracked, upTo shown: Int) {
        guard !warming, let warm else { return }
        warming = true
        if warmMessage != state.messageID {
            warmMessage = state.messageID
            warmParse = MarkdownStreamParse()
        }
        let utf8 = state.text.utf8
        let text = shown == state.received ? state.text : String(state.text[..<utf8.index(utf8.startIndex, offsetBy: shown)])
        let parse = warmParse
        ChatPerfSignal.count("chat.paceWarm")
        Task { [weak self] in
            let made = await warm(text, parse)
            guard let self else { return }
            self.warming = false
            self.warmParse = made.parse
            ChatPerfSignal.count("chat.paceWarmMs", made.seconds * 1000)
            if made.seconds < Self.lightCost { self.heavy = false }
            // Still the answer followed, and not yet shown this far (a reload in between can have
            // shown all of it: a held transcript, a replayed batch, a message written again).
            if var now = self.tracked, now.turnID == state.turnID, now.messageID == state.messageID,
               now.shown < shown, shown <= now.received, now.text.utf8.starts(with: text.utf8) {
                now.shown = shown
                self.tracked = now
                self.prefix = nil
            }
            // The list builds again either way: it shows this stretch, or, when more arrived or the
            // answer changed meanwhile, starts on the next one (nothing else would).
            if self.tracked != nil { self.reveal() }
        }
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
