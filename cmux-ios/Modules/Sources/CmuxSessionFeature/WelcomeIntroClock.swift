import Foundation
import os

/// When the welcome's intro started, and whether it plays at all.
///
/// The intro plays once per cold launch, and only when the welcome replaces the launch frame:
/// after a sign-out the welcome shows settled. The clock advances with rendered frames, each
/// step capped at 1/30 s, so a stalled main thread (first launch, font loading) pauses the intro
/// instead of skipping part of it.
///
/// `process` is the one the app uses: "once per launch" is a fact about the process, and the
/// launch frame and the welcome are two views that must agree on it. A preview or a test makes
/// its own.
@MainActor
final class WelcomeIntroClock {
    static let process = WelcomeIntroClock()

    /// Seconds of intro shown; nil until it starts, `.infinity` when settled.
    private(set) var t: Double?
    /// How long the welcome holds the launch screen's frame before the intro starts: iOS's
    /// launch-screen crossfade (about 0.25 s) plus a margin.
    static let launchCrossfade: Double = 0.3

    private var lastFrame: Date?
    private var launchFrameLeft = false
    private var decided = false
    private let log = Logger(subsystem: "dev.cmux.mobile", category: "welcome")

    init() {}

    /// The launch frame went away. A welcome first shown after this follows something else
    /// (the signed-in app, after a sign-out), so it shows settled.
    func launchFrameDidLeave() { launchFrameLeft = true }

    /// A welcome is about to show. The first one decides, once, whether the intro plays: it does
    /// when the welcome takes over from the launch frame (or is the first frame itself).
    func welcomeWillShow() {
        guard !decided else { return }
        decided = true
        if launchFrameLeft, t == nil { t = .infinity }
    }

    /// The intro is running or over.
    var hasStarted: Bool { t != nil }

    /// The intro proper is under way: the controls are on screen. Before it the welcome draws
    /// exactly the launch screen.
    var showsControls: Bool {
        #if DEBUG
        // A frozen intro (verification) shows the controls at the frozen time.
        if let frozen = Self.debugFreeze { return frozen >= 0 }
        #endif
        return (t ?? -1) >= 0
    }

    /// Starts the clock at `-launchCrossfade`: while it is below 0 the welcome draws the launch
    /// screen's frame, so iOS's crossfade from its launch screen shows one chevron.
    func startIfIdle() {
        guard t == nil else { return }
        t = -(Self.launchCrossfade + Self.debugHold)
        // When the launch mark starts moving (launch timing checks).
        log.info("intro started")
    }

    /// The intro is over for this process: a later welcome shows settled.
    func settle() { t = .infinity }

    /// The intro's time for a frame drawn at `date`.
    func time(at date: Date) -> Double {
        guard var t else { return 0 }
        #if DEBUG
        if let frozen = Self.debugFreeze { return frozen }
        #endif
        if let lastFrame {
            t += min(max(date.timeIntervalSince(lastFrame), 0), 1.0 / 30)
        }
        lastFrame = date
        self.t = t
        return t
    }

    #if DEBUG
    /// `-cmux-mobile-intro-hold <s>` (verification): rest on the launch mark first, so a screen
    /// recorder is past the launch burst when the intro starts.
    static var debugHold: Double { argument(after: "-cmux-mobile-intro-hold") ?? 0 }

    /// `-cmux-mobile-intro-freeze <s>` (verification): hold the intro at that time, for exact
    /// timeline screenshots.
    static let debugFreeze: Double? = argument(after: "-cmux-mobile-intro-freeze")

    private static func argument(after flag: String) -> Double? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return Double(arguments[index + 1])
    }
    #else
    static let debugHold: Double = 0
    #endif
}
