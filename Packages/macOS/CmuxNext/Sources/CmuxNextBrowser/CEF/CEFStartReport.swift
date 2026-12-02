import Foundation

/// How and when this process started CEF (`debug.cef`, check-first-chromium).
public nonisolated struct CEFStartReport: Equatable, Sendable {
    /// `idle`, `loading`, `loaded` (preloaded, not started), `ready`,
    /// `failed` or `shutDown`.
    public var state: String
    /// True once the framework load began before any tab asked for CEF.
    public var preloaded: Bool
    /// What ran `CefInitialize`: `tab` (a Chromium tab needed it) or a warm
    /// start reason (`restoredTab`, `newTabMenu`, `palette`). Nil before.
    public var trigger: String?
    /// Framework `dlopen` time (off the main thread).
    public var loadDuration: Duration?
    /// `CefInitialize` time (main thread).
    public var initializeDuration: Duration?
    /// Seconds since process start when `CefInitialize` returned.
    public var readyAfterLaunch: Double?
    /// The launch-time switches this process actually passed Chromium, of those a setting decides
    /// (`CEFFramePacing.switches`), sorted. Empty before CEF loads.
    ///
    /// A reader (the typing bench's A/B) needs what the process launched with, not what the store
    /// holds now: Chromium parses its command line once, so a key set afterwards changes the stored
    /// value and nothing else. Without this an arm labels itself by its intent and can measure the
    /// other arm's path — what cmux#45709 shipped.
    public var launchSwitches: [String] = []
}

extension CEFStartReport {
    /// When `CefInitialize` started and returned (`cef.initialize_start`, `cef.ready`), as offsets from now in
    /// seconds (negative: before now), for a caller whose clock reads `now` seconds since the process started:
    /// the engine start a page waited for, as launch marks. Empty before CEF is ready.
    ///
    /// - Parameter now: Seconds since the process started, on the caller's clock.
    /// - Returns: Each mark's name and its offset from now.
    public func launchMarks(now: Double) -> [(name: String, offset: Double)] {
        guard let ready = readyAfterLaunch else { return [] }
        var marks: [(name: String, offset: Double)] = []
        if let initialize = initializeDuration {
            let (seconds, attoseconds) = initialize.components
            marks.append(("cef.initialize_start", ready - (Double(seconds) + Double(attoseconds) / 1e18) - now))
        }
        marks.append(("cef.ready", ready - now))
        return marks
    }
}

extension CEFEngine {
    /// `startReport.launchMarks(now:)` plus the start's points before `CefInitialize` as `cef.step.<name>`
    /// (`start_called`, `map_waited_first_frame`, `map_done`, `keychain_done`, `launch_prep_read`, `first_frame_waited`),
    /// each once, to see which step holds `cef.initialize_start` back; and the first window's steps (see below).
    ///
    /// - Parameter now: Seconds since the process started, on the caller's clock.
    /// - Parameter page: The internal page whose browser is ready, when called from the page host.
    /// - Returns: Each mark's name and its offset from now.
    public func launchMarks(now: Double, page: (id: String, relay: CEFAgentRelay)? = nil) -> [(name: String, offset: Double)] {
        let uptime = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
        let steps: Set = ["start_called", "map_waited_first_frame", "map_done", "keychain_done", "launch_prep_read", "first_frame_waited"]
        let marks = CEFStartSteps.shared.marks
        let points = marks.filter { $0.milliseconds == 0 && steps.contains($0.name) }
        let at: (CEFStartMark) -> Double = { Double($0.startUptimeNanos) / 1e9 - uptime }
        var out = startReport.launchMarks(now: now) + points.map { ("cef.step." + $0.name, at($0)) }
        if let page {
            let adoption = page.relay.pageSpareAdoptedUptimeNanos
            let origin = adoption == nil ? "created" : "adopted"
            let offset = adoption.map { Double($0) / 1e9 - uptime } ?? 0
            out.append(("chromium_page.browser_origin.\(origin).\(page.id)", offset))
        }
        // The first page's window build (make_tab, create_window, the pump runs until OnAfterCreated,
        // first_window), each step's start and `_end`: what of chromium_page.make_start to
        // browser_created is Chromium's window and what waits on the pump (restart-to-chat).
        for name in ["make_tab", "create_window"] {
            guard let step = marks.first(where: { $0.name == name }) else { continue }
            out += [("cef.step." + name, at(step)), ("cef.step." + name + "_end", at(step) + step.milliseconds / 1_000)]
        }
        let pumps = marks.filter { $0.name == "pump" }
        if let first = pumps.first, let longest = pumps.max(by: { $0.milliseconds < $1.milliseconds }) {
            out += [("cef.step.pump_first", at(first)), ("cef.step.pump_longest", at(longest)),
                    ("cef.step.pump_longest_end", at(longest) + longest.milliseconds / 1_000)]
        }
        if let window = marks.first(where: { $0.name == "first_window" }) { out.append(("cef.step.first_window", at(window))) }
        return out
    }
}
