import Foundation

/// When the screen may hand queued session output to Ghostty (termfix r13 D1).
///
/// Ghostty renders on its own thread as soon as a batch is parsed. A program
/// that writes one update in two pieces (a row, then its live area redrawn
/// below it, as Codex and `stream20` do) reaches the phone as two chunks a
/// fraction of a millisecond apart. Fed one by one, the first piece is drawn
/// alone: a frame with the new row and no live area, the page one row off,
/// then the next frame puts it back (verifier 2026-10-19: 46 times in 66 s).
///
/// So a feed waits until the output has been quiet for `quiet`, or until the
/// oldest waiting chunk has waited `maxHold` (a steady flood still goes once
/// per frame). Bytes left over a frame's budget go at once.
public struct TerminalOutputBurst: Sendable, Equatable {
    /// Gap after the last chunk that ends a burst. Chunks of one Mac write
    /// arrive well inside it on a LAN or relay path.
    public static let quiet: TimeInterval = 0.003
    /// The longest any chunk waits for its burst to end.
    public static let maxHold: TimeInterval = 0.008

    /// When the oldest chunk not yet fed arrived.
    public private(set) var firstPending: TimeInterval?
    /// When the newest chunk arrived.
    public private(set) var lastArrival: TimeInterval?

    public init() {}

    public mutating func arrived(at now: TimeInterval) {
        if firstPending == nil { firstPending = now }
        lastArrival = now
    }

    /// A chunk that is a key's own echo goes at once: nothing waits, it came
    /// within ``echoWindow`` after a key, and it is a few plain characters (no
    /// escape sequence and no line feed), so it cannot be the first piece of a
    /// redraw (D1 above: a row, then its live area). The hold was 3.6 ms of
    /// the 8.4 ms LAN echo (terminal-speed, 2026-12-04). A second chunk before
    /// the feed is a burst again and waits as before.
    public mutating func arrived(at now: TimeInterval, bytes: Data, keyAt: TimeInterval?) {
        guard firstPending == nil, let keyAt, now >= keyAt, now - keyAt <= Self.echoWindow,
              Self.isPlainEcho(bytes) else {
            arrived(at: now)
            return
        }
        firstPending = now
        lastArrival = now - Self.quiet
    }

    /// BENCH-ONLY BRANCH (never merged): `-CmuxMobileBenchBefore` puts back the old behavior of
    /// all three I29 fixes (reclaim wait on open, burst hold on every echo, 250 ms first
    /// reattach delay), so one build measures before and after on the same pair and minutes.
    public static let benchBefore = CommandLine.arguments.contains("-CmuxMobileBenchBefore")

    /// How long after a key its echo may come and skip the hold.
    public static let echoWindow: TimeInterval = 0.5
    /// The most bytes a lone echo has (a typed character, a short completion).
    public static let echoMaxBytes = 32

    /// A few characters with no escape sequence and no line feed.
    public static func isPlainEcho(_ bytes: Data) -> Bool {
        !bytes.isEmpty && bytes.count <= echoMaxBytes && !bytes.contains(0x1B) && !bytes.contains(0x0A)
    }

    /// The clock ``arrived(at:bytes:keyAt:)`` compares: `CACurrentMediaTime`'s
    /// (mach absolute time, in seconds), so a session can stamp its keys with it.
    public static func now() -> TimeInterval {
        #if canImport(Darwin)
        return Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
        #else
        return ProcessInfo.processInfo.systemUptime
        #endif
    }

    /// The earliest time a feed may start, or nil when nothing waits.
    public var readyTime: TimeInterval? {
        guard let first = firstPending, let last = lastArrival else { return nil }
        return min(last + Self.quiet, first + Self.maxHold)
    }

    /// A feed may start now (nothing waits, or the burst ended).
    public func mayFeed(at now: TimeInterval) -> Bool {
        guard let ready = readyTime else { return true }
        return now >= ready - 0.0001
    }

    /// A batch was taken. With bytes still queued (over the frame's budget)
    /// the rest is a backlog: it goes on the next frame without a new wait.
    public mutating func fed(queueEmpty: Bool) {
        if queueEmpty {
            firstPending = nil
            lastArrival = nil
        } else {
            // Leave the times: the burst already ended, so `mayFeed` stays true.
        }
    }
}

/// The screen's feed gate: one batch with Ghostty at a time, at most one
/// started per display frame, and (r13 D1) never in the middle of a burst.
public struct TerminalFeedPacer: Sendable, Equatable {
    /// A batch is with Ghostty; the next waits for its completion.
    public private(set) var inFlight = false
    /// The next feed outside the display link waits until this time: the
    /// end of the display frame of the last feed.
    public var nextAllowed: TimeInterval = 0
    public private(set) var burst = TerminalOutputBurst()
    /// Off for A/B on the rig (`-CmuxMobileNoBurstHold`).
    public var holdsBursts: Bool

    public init(holdsBursts: Bool = true) {
        self.holdsBursts = holdsBursts
    }

    public mutating func arrived(at now: TimeInterval) { burst.arrived(at: now) }
    /// Output arrived: a key's lone echo skips the hold (``TerminalOutputBurst/arrived(at:bytes:keyAt:)``).
    public mutating func arrived(at now: TimeInterval, bytes: Data, keyAt: TimeInterval?) {
        burst.arrived(at: now, bytes: bytes, keyAt: keyAt)
    }

    /// A batch may be handed to Ghostty now.
    public func canFeed(at now: TimeInterval) -> Bool {
        !inFlight && now >= nextAllowed && (!holdsBursts || burst.mayFeed(at: now))
    }

    /// When to look again if output waits only for its burst to end.
    public func wakeTime(at now: TimeInterval) -> TimeInterval? {
        guard holdsBursts, !inFlight, let ready = burst.readyTime, ready > now else { return nil }
        return max(ready, nextAllowed)
    }

    public mutating func started(frameEnd: TimeInterval, queueEmpty: Bool) {
        inFlight = true
        nextAllowed = frameEnd
        burst.fed(queueEmpty: queueEmpty)
    }

    public mutating func finished() { inFlight = false }

    /// The queue is empty and nothing is in flight (the last step may have
    /// been an alternate screen switch): the next chunk starts a new burst.
    public mutating func drained() {
        guard !inFlight else { return }
        burst.fed(queueEmpty: true)
    }

    /// A new display frame: one more batch may go.
    public mutating func newFrame() { nextAllowed = 0 }
}
