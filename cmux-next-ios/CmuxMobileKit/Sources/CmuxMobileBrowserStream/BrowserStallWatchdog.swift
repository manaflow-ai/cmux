import Foundation

/// Notices a shown streamed page that stopped: no picture after a keyframe
/// was asked for (the decoder lost its state, the lane stopped delivering,
/// the host hung). A still page sends no frames, so silence alone is not a
/// stall: the watchdog asks the Mac for a keyframe, which a working stream
/// always answers, and acts only when that goes unanswered (the 2026-10-24
/// freeze, cmux-next-ios/verify/browser-freeze.md).
///
/// A Mac that says whether its browser host is talking (`host.heard`: the host
/// sends a heartbeat on the stream at least every 1.1 s whatever the page
/// shows) needs no such question on a still page: while it is heard the page
/// is not probed (2026-12-13: the probe every 10 s cost a still page about
/// 350 KB a minute), and when it goes silent for ``reopen`` the stream opens
/// again without asking a host that is not answering. Input that brings no
/// picture, and a decoder that asked for a keyframe, are watched either way.
///
/// Pure and clocked by the caller; ``StreamedBrowserModel`` feeds it and
/// carries out what ``check(at:)`` returns.
struct BrowserStallWatchdog {
    /// No picture for this long while shown: ask for a keyframe.
    static let idleProbe: Duration = .seconds(10)
    /// Input went to the page and no picture came for this long: ask sooner.
    static let inputProbe: Duration = .seconds(2)
    /// A keyframe asked for and nothing shown this long: the decoder starts over.
    static let restartDecoder: Duration = .seconds(3)
    /// ...and this long: the stream opens again.
    static let reopen: Duration = .seconds(6)

    enum Action: Equatable {
        case none
        case askKeyframe
        case restartDecoder
        case reopen
    }

    /// Since when the stream has been watched (open and shown); nil: not watching.
    private(set) var watchingSince: ContinuousClock.Instant?
    private var lastPicture: ContinuousClock.Instant?
    private var lastInput: ContinuousClock.Instant?
    /// The oldest keyframe request no picture has answered yet.
    private var asked: ContinuousClock.Instant?
    private var restarted = false
    /// What the stream last said of its host: nil, nothing (an older Mac);
    /// else whether it is heard, and since when it has been silent.
    private var hostLive: Bool?
    private var silentSince: ContinuousClock.Instant?

    var watching: Bool { watchingSince != nil }

    mutating func start(at now: ContinuousClock.Instant) {
        self = Self()
        watchingSince = now
    }

    mutating func stop() {
        self = Self()
    }

    mutating func pictureShown(at now: ContinuousClock.Instant) {
        lastPicture = now
        asked = nil
        restarted = false
    }

    /// The decoder (or the watchdog itself) asked the Mac for a keyframe.
    mutating func keyframeAsked(at now: ContinuousClock.Instant) {
        guard watching, asked == nil else { return }
        asked = now
    }

    mutating func inputSent(at now: ContinuousClock.Instant) {
        lastInput = now
    }

    /// The stream said whether its host is heard (`host.heard`).
    mutating func hostHeard(_ live: Bool, at now: ContinuousClock.Instant) {
        guard watching else { return }
        hostLive = live
        silentSince = live ? nil : (silentSince ?? now)
    }

    mutating func check(at now: ContinuousClock.Instant) -> Action {
        guard let watchingSince else { return .none }
        if let asked {
            let waited = asked.duration(to: now)
            if waited >= Self.reopen {
                return .reopen
            }
            if waited >= Self.restartDecoder, !restarted {
                restarted = true
                return .restartDecoder
            }
            return .none
        }
        // A silent host: nothing it is asked will be answered.
        if let silentSince {
            return silentSince.duration(to: now) >= Self.reopen ? .reopen : .none
        }
        let last = lastPicture ?? watchingSince
        let inputUnanswered = lastInput.map { $0 > last && $0.duration(to: now) >= Self.inputProbe } ?? false
        // A host that is heard and a page that shows nothing new: a still page.
        let idle = hostLive != true && last.duration(to: now) >= Self.idleProbe
        if inputUnanswered || idle {
            asked = now
            return .askKeyframe
        }
        return .none
    }
}
