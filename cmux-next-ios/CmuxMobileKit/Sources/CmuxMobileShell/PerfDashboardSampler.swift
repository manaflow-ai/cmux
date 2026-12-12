// DEBUG and Demo builds only (compiled out of Release): the live performance dashboard's sampler.
//
// Any code reports a named number with no compile dependency, by posting to `NotificationCenter.default`
// (from any thread):
//   "cmux.perf.gauge"  userInfo ["name": String, "value": Double]   last value wins per 1 s window
//   "cmux.perf.count"  userInfo ["name": String, "by": Double]      summed per 1 s window
//   "cmux.perf.event"  userInfo ["name": String, "detail": String]  forwarded as a timeline marker
// e.g. gauge `chat.rows`, count `chat.pagesIn`, event `bench.phase`. The dashboard draws a chart for
// every name it receives; nothing here knows the names.
//
// Switches (Settings > Developer > Switches, `cmux-dev://switch?name=NAME&value=VALUE`, `scripts/switch.sh`):
//   perf.dashboard        off | on      off by default; off means no display link, no timer, no observer
//   perf.dashboard.host   the collector Mac's address (an IP, a .local name or a Tailscale name)
//   perf.dashboard.port   optional (default 17350 over http, 443 over https)
// One launch, nothing stored: the launch environment's CMUX_MOBILE_PERF_DASHBOARD=HOST[:PORT].
// A host ending in `.ts.net` is reached over https (`tailscale serve`); any other over plain http, which
// the app's `NSAllowsLocalNetworking` allows for private IP addresses, `.local` and unqualified names.
// A tailnet address (100.64.0.0/10) is none of those: App Transport Security refuses URLSession's
// plain http to it (NSURLErrorDomain -1022, both of Aziz's iPhones, 2026-12-06), so the post to one
// goes over a plain TCP connection (`PerfDashboardPlainPost`), which that policy does not cover.
// Both go through the egress gate (docs/privacy.md, "Egress gate"). The gate already passes IP literals,
// `.local`, `.ts.net` and unqualified names; a collector at a public DNS name passes because the person named it
// (`CmuxEgress.allowNamed`, which lets that host through for the rest of the process, as for any setting).
// The collector is `scripts/perf-dashboard.py`. Only numbers, the names above, the build's label, one of
// a few fixed words for the list on screen (`PerfScreenProbe`) and, for each time the main thread was
// held, the names of the functions it was running (`PerfStallSampler`: the app's and the system's code
// symbols, or a system library's name and a place in it, never an argument or a value) leave the phone.
//
// Each sample also carries, beside `frames`:
//   "ledger"  what the main thread did between frames (`PerfFrameLedger.summary`): its CPU time a
//             frame, and the frames late by its doing. `frames.hitchMsPerS` counts a link called at
//             30 Hz on a still screen as late; `ledger.lateMs` does not.
//   "holds"   every hold of the main thread of 12 ms or more in the second, added up
//   "causes"  the same time by the app's innermost function on the stack, "roots" by its outermost
//   "stalls"  the second's longest holds of `PerfDashboardCore.stallBar` or more, each with its stacks
//   "screen"  chat | workspaces | chief | other
// The stall sampler signals the main thread while it is held. To send samples without it (to measure
// its cost, or should it ever disturb the app): the switch `perf.dashboard.stalls` at `off`
// (`cmux-dev://switch?name=perf.dashboard.stalls&value=off`; any other value, or none, is on), or for
// one launch CMUX_MOBILE_PERF_DASHBOARD_STALLS=0. CMUX_MOBILE_PERF_INDUCE holds the main thread on
// request (`PerfInduce`).
#if os(iOS) && DEBUG
import CmuxEgress
import CmuxMobileDesign
import CmuxMobileModel
import Darwin
import Foundation
import Network
import os
import UIKit

/// Starts and stops the sampler as the `perf.dashboard` switches change. Main actor: it owns the
/// display-link subscription and the observers; the sampling itself runs on `PerfDashboardCore`'s queue.
@MainActor
public final class PerfDashboardSampler {
    public static let shared = PerfDashboardSampler()

    static let hostSwitch = "perf.dashboard.host"
    static let portSwitch = "perf.dashboard.port"
    static let defaultPort = 17350

    private let log = Logger(subsystem: "dev.cmux.mobile", category: "perf-dashboard")
    private var core: PerfDashboardCore?
    private var endpoint: URL?
    private var timer: DispatchSourceTimer?
    private var frameToken: FrameClock.Token?
    private var observers: [NSObjectProtocol] = []
    private var defaultsObserver: NSObjectProtocol?
    private var mainThreadPort: thread_act_t?
    private var deviceReadAt: CFTimeInterval = 0
    private var meter: PerfFrameMeter?
    private let screen = PerfScreenProbe()
    private var screenNow = PerfScreenProbe.other
    private var holdToken: Int?
    /// `CMUX_MOBILE_PERF_DASHBOARD_STALLS=0` in the launch environment, or the switch
    /// `perf.dashboard.stalls` at `off`: samples go out without the stall sampler.
    static let stallsVariable = "CMUX_MOBILE_PERF_DASHBOARD_STALLS"
    static let stallsSwitch = "perf.dashboard.stalls"
    private var stallsOn = true

    static func stallsWanted(in defaults: UserDefaults = .standard,
                             environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment[stallsVariable] != "0" && defaults.string(forKey: DevSwitches.key(stallsSwitch)) != "off"
    }

    private init() {}

    /// Called once at DEBUG launch: starts the sampler when the switch is on, and follows later changes.
    public func startIfRequested() {
        if defaultsObserver == nil {
            defaultsObserver = NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { PerfDashboardSampler.shared.reconfigure() }
            }
        }
        reconfigure()
    }

    /// One launch's collector, `HOST` or `HOST:PORT`, in the launch environment: on for that launch
    /// whatever the switches say, and nothing is stored (a bench run on a shared simulator,
    /// `scripts/chat-scroll-bench.sh --dashboard`).
    static let launchVariable = "CMUX_MOBILE_PERF_DASHBOARD"

    /// The collector's ingest URL, or nil when the switch is off or no host is set.
    static func ingestURL(in defaults: UserDefaults = .standard,
                          environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let launch = environment[launchVariable], !launch.isEmpty {
            let parts = launch.split(separator: ":", maxSplits: 1).map(String.init)
            return ingestURL(host: parts[0], port: parts.count > 1 ? Int(parts[1]) : nil)
        }
        guard DevSwitch.perfDashboard.current(in: defaults) == "on",
              let host = defaults.string(forKey: DevSwitches.key(hostSwitch))
        else { return nil }
        return ingestURL(host: host, port: defaults.string(forKey: DevSwitches.key(portSwitch)).flatMap { Int($0) })
    }

    private static func ingestURL(host: String, port: Int?) -> URL? {
        guard DevSwitches.isValidValue(host) else { return nil }
        let secure = host.lowercased().hasSuffix(".ts.net")
        var components = URLComponents()
        components.scheme = secure ? "https" : "http"
        components.host = host
        if let port, (1...65535).contains(port) {
            components.port = port
        } else if !secure {
            components.port = defaultPort
        }
        components.path = "/ingest"
        return components.url
    }

    private func reconfigure() {
        let wanted = Self.ingestURL()
        let stalls = Self.stallsWanted()
        guard wanted != endpoint || (wanted != nil && stalls != stallsOn) else { return }
        stop()
        endpoint = wanted
        stallsOn = stalls
        if let wanted { start(wanted) }
    }

    private func start(_ url: URL) {
        // The main thread's port, taken once (this runs on the main thread) and kept for the process.
        let mainThread: thread_act_t
        if let mainThreadPort {
            mainThread = mainThreadPort
        } else {
            mainThread = mach_thread_self()
            mainThreadPort = mainThread
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let core = PerfDashboardCore(endpoint: url, mainThread: mainThread, device: Self.deviceLabel())
        self.core = core
        deviceReadAt = 0

        let meter = PerfFrameMeter()
        meter.start()
        self.meter = meter
        frameToken = FrameClock.shared.subscribe { [weak self] tick in
            core.frame(timestamp: tick.timestamp, nominal: tick.nominal, reading: meter.tick())
            self?.readDeviceState(at: tick.timestamp, into: core)
        }
        // What the main thread was running each time it was held (`PerfStallSampler`), beside the
        // monitor's own reading of the same holds when Settings > Developer > Performance is on.
        if stallsOn {
            holdToken = PerfStallSampler.shared.listen { [weak self] hold in
                core.hold(hold, tracking: RunLoop.current.currentMode == .tracking, screen: self?.screenNow ?? PerfScreenProbe.other)
            }
        }
        PerfInduce.scheduleIfRequested { core.event("perf.induce", $0) }

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: Notification.Name("cmux.perf.gauge"), object: nil, queue: nil) { note in
                guard let name = note.userInfo?["name"] as? String,
                      let value = PerfDashboardCore.number(note.userInfo?["value"]) else { return }
                core.gauge(name, value)
            },
            center.addObserver(forName: Notification.Name("cmux.perf.count"), object: nil, queue: nil) { note in
                guard let name = note.userInfo?["name"] as? String else { return }
                core.count(name, PerfDashboardCore.number(note.userInfo?["by"]) ?? 1)
            },
            center.addObserver(forName: Notification.Name("cmux.perf.event"), object: nil, queue: nil) { note in
                guard let name = note.userInfo?["name"] as? String else { return }
                core.event(name, (note.userInfo?["detail"] as? String) ?? "")
            },
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { _ in
                core.memoryWarning()
            },
            // The display link pauses in the background: the gap across it is not a frame.
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
                core.resetFrameClock()
            },
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { _ in
                core.resetFrameClock()
            },
        ]

        self.timer = Self.makeTimer(core)
        core.event("perf.start", "")
        log.notice("perf dashboard: sampling to \(url.absoluteString, privacy: .public)")
    }

    /// The once-a-second timer on the core's queue. Made outside the main actor: a handler written
    /// in `start` took the main actor's isolation with it, and the first tick on the core's queue
    /// failed that check and ended the app (every launch with the switch on, 2026-12-04).
    private nonisolated static func makeTimer(_ core: PerfDashboardCore) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: core.queue)
        timer.schedule(deadline: .now() + 1, repeating: 1.0, leeway: .milliseconds(50))
        timer.setEventHandler { @Sendable in core.sample() }
        timer.resume()
        return timer
    }

    private func stop() {
        guard core != nil else { return }
        timer?.cancel()
        timer = nil
        if let frameToken { FrameClock.shared.unsubscribe(frameToken) }
        frameToken = nil
        if let holdToken { PerfStallSampler.shared.unlisten(holdToken) }
        holdToken = nil
        meter?.stop()
        meter = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        core?.shutdown()
        core = nil
        log.notice("perf dashboard: stopped")
    }

    /// Battery and foreground state and the list on screen, read on the main thread about once a second.
    private func readDeviceState(at timestamp: CFTimeInterval, into core: PerfDashboardCore) {
        guard timestamp - deviceReadAt >= 1 else { return }
        deviceReadAt = timestamp
        let device = UIDevice.current
        let charging = device.batteryState == .charging || device.batteryState == .full
        core.device(battery: Double(device.batteryLevel), charging: charging,
                    active: UIApplication.shared.applicationState == .active)
        if let meter {
            screenNow = meter.counted { screen.read() }
            core.screen(screenNow, meterMs: meter.takeSelfMs())
        }
    }

    /// What the dashboard labels the session with: hardware model, iOS and the build. No device name.
    private static func deviceLabel() -> [String: String] {
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let info = Bundle.main.infoDictionary ?? [:]
        func text(_ key: String) -> String { (info[key] as? String) ?? "" }
        return [
            "model": model,
            "os": "iOS " + UIDevice.current.systemVersion,
            "bundle": Bundle.main.bundleIdentifier ?? "",
            "version": text("CFBundleShortVersionString"),
            "build": text("CFBundleVersion"),
            "tag": text("CmuxMobileDevTag"),
            "commit": text("CmuxMobileSourceCommit"),
            "session": String(UUID().uuidString.prefix(8)),
        ]
    }
}

/// A failed post's reason as the log says it: "NSURLErrorDomain -1022".
struct PerfDashboardPostError: Error, CustomStringConvertible {
    var domain: String
    var code: Int
    var description: String { "\(domain) \(code)" }
}

/// One `POST` over a plain TCP connection, for a collector at a tailnet address: URLSession's plain
/// http to 100.64.0.0/10 is refused by App Transport Security, which Network.framework is not under.
enum PerfDashboardPlainPost {
    /// The egress gate's name for this client.
    static let site = "CmuxMobileShell.PerfDashboardPlainPost"

    /// An IPv4 literal in 100.64.0.0/10 (Tailscale's range).
    static func isTailnetAddress(_ host: String) -> Bool {
        let fields = host.split(separator: ".", omittingEmptySubsequences: false)
        let parts = fields.compactMap { UInt8($0) }
        return fields.count == 4 && parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }

    /// Sends `body` to `url` and calls `done` once, on `queue`, with the answer's status (nil: none
    /// came in 5 s) and the connection's error.
    static func send(_ body: Data, to url: URL, on queue: DispatchQueue, done: @escaping @Sendable (Int?, (any Error)?) -> Void) {
        guard let host = url.host, let port = NWEndpoint.Port(rawValue: UInt16(clamping: url.port ?? 80)) else {
            queue.async { done(nil, nil) }
            return
        }
        let connection = CmuxEgress.connection(host: NWEndpoint.Host(host), port: port, using: .tcp, site: site)
        let called = OSAllocatedUnfairLock(initialState: false)
        let finish: @Sendable (Int?, (any Error)?) -> Void = { status, error in
            let first = called.withLock { was -> Bool in
                defer { was = true }
                return !was
            }
            guard first else { return }
            connection.cancel()
            done(status, error)
        }
        let path = url.path.isEmpty ? "/" : url.path
        let head = "POST \(path) HTTP/1.1\r\nHost: \(host):\(port.rawValue)\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.stateUpdateHandler = { state in
            switch state {
            case .failed(let error), .waiting(let error): finish(nil, error)
            case .cancelled: finish(nil, nil)
            default: break
            }
        }
        connection.start(queue: queue)
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { error in
            if let error { finish(nil, error) }
        })
        // The status line, "HTTP/1.1 200 OK".
        connection.receive(minimumIncompleteLength: 12, maximumLength: 4096) { data, _, _, error in
            let line = data.map { String(decoding: $0.prefix(16), as: UTF8.self) } ?? ""
            let fields = line.split(separator: " ")
            finish(line.hasPrefix("HTTP/") && fields.count > 1 ? Int(fields[1]) : nil, error)
        }
        queue.asyncAfter(deadline: .now() + 5) { finish(nil, PerfDashboardPostError(domain: "timeout", code: 5)) }
    }
}

/// The sampler's shared state and its once-a-second work. Every thread reaches the state through one
/// lock; `sample()` and the upload run on `queue`, never on the main thread.
final class PerfDashboardCore: Sendable {
    struct Event: Sendable {
        var t: Double
        var name: String
        var detail: String
    }

    struct State: Sendable {
        // Written by the main thread's display link.
        var intervals: [Double] = []
        /// The frames that came with a reading of the main thread (`PerfFrameMeter`).
        var ledger: [PerfFrameLedger.Frame] = []
        var screen = ""
        var meterMs: Double = 0
        /// The second's holds of the main thread: all of them added up, and the longest kept whole.
        var holds = HoldSums()
        var stalls: [Stall] = []
        var lastFrame: CFTimeInterval?
        var expected: Double = 1.0 / 60
        var battery: Double = -1
        var charging = false
        var active = true
        // Written by whoever posts.
        var gauges: [String: Double] = [:]
        var counts: [String: Double] = [:]
        var events: [Event] = []
        var memoryWarnings = 0
        // The sampling queue's own.
        var lastSampleAt: UInt64?
        var lastMainCPU: Double?
        var pending: [Data] = []
        var inFlight = 0
        var failures = 0
        var retryAfter: UInt64 = 0
        /// Set on the queue by `shutdown()`: no sample is made and no post starts after it.
        var stopped = false
    }

    /// One hold kept whole for the collector: when it ended, how long, how much of it the thread
    /// ran, the stacks taken, where the app was, and its causes and roots with their stacks.
    struct Stall: Sendable {
        var hold: PerfStallSampler.Hold
        var tracking: Bool
        var screen: String
    }

    /// A second's holds added up.
    struct HoldSums: Sendable {
        var count = 0
        var ms: Double = 0
        var cpuMs: Double = 0
        var maxMs: Double = 0
        var over25 = 0
        var over50 = 0
        var over100 = 0
        var over250 = 0
        var noStack = 0
        /// Holds left out of everything above: the sampler's own thread did not run for `watcherGap`
        /// or longer in them, so the app was suspended (or the system ran neither thread).
        var notRun = 0
        /// By cause: its time, how much of that the thread ran (the hold's own share, by time), and the holds.
        var causes: [String: (ms: Double, cpu: Double, count: Int)] = [:]
        var roots: [String: Double] = [:]
    }

    /// A hold this long goes to the collector whole, with its stacks: a frame and a half at 60 Hz.
    static let stallBar: Double = 25
    /// The sampler's own thread wakes every few milliseconds while the main thread is held. A hold
    /// in which it did not run for this long (ms) is not the main thread's work: the app was in
    /// the background, suspended, or the system gave the process no core. It is counted, not kept.
    static let watcherGap: Double = 150
    /// Holds kept whole from one second (the longest), the causes of one (the largest), and the
    /// length of one stack as text (its innermost frames, then the app's own up to the one that
    /// began the work): a second's stalls stay near 20 KB at the most.
    static let stallsKept = 4
    static let partsKept = 2
    static let stackLength = 2400
    static let causesKept = 8
    static let rootsKept = 4
    static let causeNames = 48

    /// One window's worth of what the other threads wrote.
    private struct Window: Sendable {
        var ledger: [PerfFrameLedger.Frame]
        var screen: String
        var meterMs: Double
        var holds: HoldSums
        var stalls: [Stall]
        var intervals: [Double]
        var expected: Double
        var battery: Double
        var charging: Bool
        var active: Bool
        var gauges: [String: Double]
        var counts: [String: Double]
        var events: [Event]
        var memoryWarnings: Int
        var elapsed: Double
        var mainCPUBefore: Double?
    }

    static let maxNames = 96
    static let maxEvents = 32
    static let maxPending = 300
    static let maxBatch = 60
    /// A post's samples add up to this many bytes at the most (after the first): seconds full of
    /// stalls, queued while the collector was away, still fit the collector's limit for one body.
    static let maxBatchBytes = 512 * 1024

    /// The egress gate's name for this client.
    static let site = "CmuxMobileShell.PerfDashboardCore"
    let queue = DispatchQueue(label: "dev.cmux.mobile.perf-dashboard", qos: .utility)
    private let log = Logger(subsystem: "dev.cmux.mobile", category: "perf-dashboard")
    private let endpoint: URL
    private let mainThread: thread_act_t
    private let deviceJSON: Data
    private let session: URLSession
    /// Posts go over a plain TCP connection, not URLSession (a tailnet address; a test can ask for it).
    private let plainSocket: Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(endpoint: URL, mainThread: thread_act_t, device: [String: String], plainSocket: Bool? = nil) {
        self.endpoint = endpoint
        // The person named the collector (a switch or the launch environment): a public DNS name passes the gate.
        CmuxEgress.allowNamed(endpoint)
        self.plainSocket = plainSocket ?? PerfDashboardPlainPost.isTailnetAddress(endpoint.host ?? "")
        self.mainThread = mainThread
        deviceJSON = (try? JSONSerialization.data(withJSONObject: device)) ?? Data("{}".utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 5
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 1
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = CmuxEgress.session(site: Self.site, configuration: configuration)
    }

    /// Ends the session on the queue, behind any sample that is running, so no post starts on an
    /// ended session (the switch off, or the host changed, while a tick is between its start and its
    /// post). URLSession has raised "Task created in a session that has been invalidated" for that;
    /// on the iOS 27.2 simulator it does not (the task just fails, 2026-12-06), so this is a guard,
    /// not the fix of a crash that was reproduced.
    func shutdown() {
        queue.async { [self] in
            state.withLock { $0.stopped = true }
            session.invalidateAndCancel()
        }
    }

    // MARK: Inputs (any thread)

    static func number(_ value: Any?) -> Double? {
        if let double = value as? Double { return double.isFinite ? double : nil }
        if let int = value as? Int { return Double(int) }
        if let number = value as? NSNumber {
            let double = number.doubleValue
            return double.isFinite ? double : nil
        }
        return nil
    }

    func frame(timestamp: CFTimeInterval, nominal: CFTimeInterval, reading: PerfFrameMeter.Reading? = nil) {
        state.withLock { state in
            if nominal > 0.001 { state.expected = nominal }
            if let last = state.lastFrame, timestamp > last, state.intervals.count < 1024 {
                state.intervals.append(timestamp - last)
                // The first tick after a pause has no frame before it: its reading spans the pause.
                if let reading {
                    state.ledger.append(PerfFrameLedger.Frame(interval: timestamp - last, nominal: nominal, cpuMs: reading.cpuMs,
                                                              busyMs: reading.busyMs, tracking: reading.tracking))
                }
            }
            state.lastFrame = timestamp
        }
    }

    /// The list on screen (`PerfScreenProbe`), and what the meter's own reads cost the main thread (ms).
    func screen(_ label: String, meterMs: Double) {
        state.withLock { state in
            state.screen = label
            state.meterMs += meterMs
        }
    }

    /// One hold of the main thread (`PerfStallSampler`): added to the second's sums, and kept whole
    /// when it is among the second's longest of `stallBar` or more.
    func hold(_ hold: PerfStallSampler.Hold, tracking: Bool, screen: String) {
        state.withLock { state in
            guard hold.gapMs < Self.watcherGap else {
                state.holds.notRun += 1
                return
            }
            state.holds.count += 1
            state.holds.ms += hold.ms
            state.holds.cpuMs += hold.cpuMs
            state.holds.maxMs = max(state.holds.maxMs, hold.ms)
            if hold.ms >= 25 { state.holds.over25 += 1 }
            if hold.ms >= 50 { state.holds.over50 += 1 }
            if hold.ms >= 100 { state.holds.over100 += 1 }
            if hold.ms >= 250 { state.holds.over250 += 1 }
            if hold.stacks == 0 { state.holds.noStack += 1 }
            let ran = hold.ms > 0 ? min(1, hold.cpuMs / hold.ms) : 0
            for part in hold.parts {
                let key = state.holds.causes[part.cause] != nil || state.holds.causes.count < Self.causeNames ? part.cause : "other causes"
                let before = state.holds.causes[key] ?? (ms: 0, cpu: 0, count: 0)
                state.holds.causes[key] = (ms: before.ms + part.ms, cpu: before.cpu + part.ms * ran, count: before.count + 1)
            }
            for part in hold.roots {
                let key = state.holds.roots[part.cause] != nil || state.holds.roots.count < Self.causeNames ? part.cause : "other roots"
                state.holds.roots[key, default: 0] += part.ms
            }
            guard hold.ms >= Self.stallBar else { return }
            state.stalls.append(Stall(hold: hold, tracking: tracking, screen: screen))
            if state.stalls.count > Self.stallsKept {
                state.stalls.sort { $0.hold.ms > $1.hold.ms }
                state.stalls.removeLast(state.stalls.count - Self.stallsKept)
            }
        }
    }

    func resetFrameClock() {
        state.withLock { $0.lastFrame = nil }
    }

    func device(battery: Double, charging: Bool, active: Bool) {
        state.withLock { state in
            state.battery = battery
            state.charging = charging
            state.active = active
        }
    }

    func gauge(_ name: String, _ value: Double) {
        let key = String(name.prefix(64))
        state.withLock { state in
            if state.gauges[key] != nil || state.gauges.count < Self.maxNames { state.gauges[key] = value }
        }
    }

    /// The frame interval the display link kept in this window: `nominal` (what the link said the
    /// next frame was due in), unless the ticks came at a steady whole multiple of it. On a screen
    /// where nothing moves, iOS calls the link at 30 Hz while it still names a 60 Hz target: an
    /// iPhone 16 Plus reported 239 idle seconds as "30 fps of 60, 30 dropped, 500 ms late a second,
    /// longest frame 33.3 ms" with its main thread at 1 to 4 percent (2026-12-07). Those are not
    /// drops: no frame was late, the link was called half as often. A window counts as a steady
    /// slower cadence when nine in ten of its gaps are within a tenth of its median gap and the
    /// median is two or more frames; a window with real hitches in it keeps the nominal interval.
    static func cadence(of intervals: [Double], nominal: Double) -> Double {
        guard nominal > 0.001, intervals.count >= 8 else { return nominal }
        let median = intervals.sorted()[intervals.count / 2]
        let multiple = (median / nominal).rounded()
        guard multiple >= 2, abs(median - multiple * nominal) < nominal * 0.2 else { return nominal }
        let steady = intervals.filter { abs($0 - median) < median * 0.1 }.count
        return steady * 10 >= intervals.count * 9 ? median : nominal
    }

    func count(_ name: String, _ by: Double) {
        let key = String(name.prefix(64))
        state.withLock { state in
            if state.counts[key] != nil || state.counts.count < Self.maxNames { state.counts[key, default: 0] += by }
        }
    }

    func event(_ name: String, _ detail: String) {
        let event = Event(t: Date().timeIntervalSince1970, name: String(name.prefix(64)), detail: String(detail.prefix(200)))
        state.withLock { state in
            if state.events.count < Self.maxEvents { state.events.append(event) }
        }
    }

    func memoryWarning() {
        state.withLock { $0.memoryWarnings += 1 }
        event("memory.warning", "")
    }

    // MARK: Sampling (on `queue`)

    func sample() {
        // A tick the timer had already handed to the queue when the sampler stopped.
        guard !state.withLock({ $0.stopped }) else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let wall = Date().timeIntervalSince1970
        let memory = Self.memory()
        let threads = Self.threadUsage()
        let mainCPU = Self.cpuSeconds(of: mainThread)
        let window: Window = state.withLock { state in
            let elapsed = state.lastSampleAt.map { Double(now &- $0) / 1_000_000_000 } ?? 1
            let window = Window(
                ledger: state.ledger, screen: state.screen, meterMs: state.meterMs, holds: state.holds, stalls: state.stalls,
                intervals: state.intervals, expected: state.expected, battery: state.battery,
                charging: state.charging, active: state.active, gauges: state.gauges, counts: state.counts,
                events: state.events, memoryWarnings: state.memoryWarnings, elapsed: max(0.001, elapsed),
                mainCPUBefore: state.lastMainCPU
            )
            state.intervals.removeAll(keepingCapacity: true)
            state.ledger.removeAll(keepingCapacity: true)
            state.meterMs = 0
            state.holds = HoldSums()
            state.stalls.removeAll(keepingCapacity: true)
            state.gauges.removeAll(keepingCapacity: true)
            state.counts.removeAll(keepingCapacity: true)
            state.events.removeAll(keepingCapacity: true)
            state.lastSampleAt = now
            state.lastMainCPU = mainCPU
            return window
        }

        // Frames: the gaps between display-link ticks on the main run loop (common modes), summed with
        // the same math as the frame log (a hitch is a gap over 1.5 frames; hitch time is the time late).
        let expected = Self.cadence(of: window.intervals, nominal: window.expected)
        let stats = FrameIntervalStats(label: "perf", intervals: window.intervals, expected: expected)
        var stall50 = 0
        var stall250 = 0
        for interval in window.intervals {
            if interval > 0.05 { stall50 += 1 }
            if interval > 0.25 { stall250 += 1 }
        }
        var mainPercent = 0.0
        if let mainCPU, let before = window.mainCPUBefore { mainPercent = max(0, (mainCPU - before) / window.elapsed * 100) }

        func round2(_ value: Double) -> Double { value.isFinite ? (value * 100).rounded() / 100 : 0 }
        let megabyte = 1024.0 * 1024.0
        var sample: [String: Any] = [
            "t": (wall * 1000).rounded() / 1000,
            "dt": round2(window.elapsed),
            "active": window.active,
            "mem": [
                "footprintMB": round2(Double(memory.footprint) / megabyte),
                "residentMB": round2(Double(memory.resident) / megabyte),
                "availableMB": round2(Double(os_proc_available_memory()) / megabyte),
                "warnings": window.memoryWarnings,
            ] as [String: Any],
            "cpu": [
                "process": round2(threads.percent),
                "main": round2(mainPercent),
                "threads": threads.count,
            ] as [String: Any],
            "frames": [
                "fps": round2(Double(stats.frames) / window.elapsed),
                "targetFps": round2(expected > 0 ? 1 / expected : 0),
                "dropped": stats.droppedFrames,
                "hitchMsPerS": round2(stats.hitchMsPerSecond),
                "longestMs": round2(stats.maxMs),
                "stall50": stall50,
                "stall250": stall250,
            ] as [String: Any],
            "thermal": ProcessInfo.processInfo.thermalState.rawValue,
            "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "battery": round2(window.battery),
            "charging": window.charging,
        ]
        if !window.ledger.isEmpty {
            var ledger = PerfFrameLedger.summary(window.ledger).mapValues(round2)
            ledger["meterMs"] = round2(window.meterMs)
            sample["ledger"] = ledger
        }
        if !window.screen.isEmpty { sample["screen"] = window.screen }
        if window.holds.count > 0 || window.holds.notRun > 0 {
            let holds = window.holds
            sample["holds"] = [
                "n": Double(holds.count), "ms": round2(holds.ms), "cpuMs": round2(holds.cpuMs), "maxMs": round2(holds.maxMs),
                "n25": Double(holds.over25), "n50": Double(holds.over50), "n100": Double(holds.over100), "n250": Double(holds.over250),
                "noStack": Double(holds.noStack), "notRun": Double(holds.notRun),
            ] as [String: Double]
            var causes: [[String: Any]] = []
            let byTime = holds.causes.sorted { first, second in
                first.value.ms != second.value.ms ? first.value.ms > second.value.ms : first.key < second.key
            }
            for cause in byTime.prefix(Self.causesKept) {
                causes.append(["c": String(cause.key.prefix(160)), "ms": round2(cause.value.ms), "cpu": round2(cause.value.cpu), "n": cause.value.count])
            }
            sample["causes"] = causes
            var roots: [[String: Any]] = []
            let rootsByTime = holds.roots.sorted { first, second in
                first.value != second.value ? first.value > second.value : first.key < second.key
            }
            for root in rootsByTime.prefix(Self.rootsKept) {
                roots.append(["c": String(root.key.prefix(160)), "ms": round2(root.value)])
            }
            sample["roots"] = roots
        }
        if !window.stalls.isEmpty {
            var stalls: [[String: Any]] = []
            for stall in window.stalls.sorted(by: { $0.hold.endedAt < $1.hold.endedAt }) {
                var parts: [[String: Any]] = []
                for part in stall.hold.parts.prefix(Self.partsKept) {
                    let stack = String(part.stack.prefix(Self.stackLength))
                    parts.append(["c": String(part.cause.prefix(160)), "ms": round2(part.ms), "stack": stack])
                }
                var roots: [[String: Any]] = []
                for part in stall.hold.roots.prefix(Self.partsKept) {
                    roots.append(["c": String(part.cause.prefix(160)), "ms": round2(part.ms)])
                }
                var one: [String: Any] = [:]
                one["t"] = (stall.hold.endedAt * 1000).rounded() / 1000
                one["ms"] = round2(stall.hold.ms)
                one["cpuMs"] = round2(stall.hold.cpuMs)
                one["stacks"] = stall.hold.stacks
                one["gapMs"] = round2(stall.hold.gapMs)
                one["tracking"] = stall.tracking
                one["screen"] = stall.screen
                one["parts"] = parts
                one["roots"] = roots
                stalls.append(one)
            }
            sample["stalls"] = stalls
        }
        // Trial build only: which arm this second ran in (the chat-zero fixes that were on, a bit each).
        var gauges = window.gauges.mapValues(round2)
        gauges["zero.fixes"] = Double(ZeroTrial.fixesOn())
        sample["gauges"] = gauges
        if !window.counts.isEmpty { sample["counts"] = window.counts.mapValues(round2) }
        if !window.events.isEmpty {
            sample["events"] = window.events.map { event -> [String: Any] in
                ["t": (event.t * 1000).rounded() / 1000, "name": event.name, "detail": event.detail]
            }
        }
        // `data(withJSONObject:)` raises (it does not throw) for a value JSON cannot hold: asked first.
        guard JSONSerialization.isValidJSONObject(sample),
              let data = try? JSONSerialization.data(withJSONObject: sample) else {
            log.error("perf dashboard: a sample could not be written as JSON; dropped")
            return
        }
        enqueue(data, now: now)
    }

    /// Queues one sample and, when nothing is in flight and no back-off is running, posts the oldest
    /// batch. The queue is bounded (the oldest go first); a failed post waits 2, 4, ... 30 s.
    private func enqueue(_ data: Data, now: UInt64) {
        let batch: [Data] = state.withLock { state in
            state.pending.append(data)
            let over = state.pending.count - Self.maxPending
            if over > 0 {
                state.pending.removeFirst(over)
                state.inFlight = max(0, state.inFlight - over)
            }
            guard !state.stopped, state.inFlight == 0, now >= state.retryAfter else { return [] }
            var batch: [Data] = []
            var bytes = 0
            for sample in state.pending.prefix(Self.maxBatch) {
                if !batch.isEmpty, bytes + sample.count > Self.maxBatchBytes { break }
                batch.append(sample)
                bytes += sample.count
            }
            state.inFlight = batch.count
            return batch
        }
        guard !batch.isEmpty else { return }
        var body = Data("{\"v\":1,\"device\":".utf8)
        body.append(deviceJSON)
        body.append(Data(",\"samples\":[".utf8))
        for (index, sample) in batch.enumerated() {
            if index > 0 { body.append(0x2C) }
            body.append(sample)
        }
        body.append(Data("]}".utf8))
        let lock = state
        let log = log
        let target = endpoint.absoluteString
        let done: @Sendable (Int?, (any Error)?) -> Void = { status, error in
            let ok = status.map { (200..<300).contains($0) } ?? false
            let finished = DispatchTime.now().uptimeNanoseconds
            // The first failure and the first success after failures are said once each, so a
            // dashboard that stays empty has its reason in the log (-1022: App Transport Security
            // refused the address; -1009: Local Network is off for the app; -1004: no collector).
            let (firstFailure, recovered): (Bool, Bool) = lock.withLock { state in
                let before = state.failures
                if ok {
                    state.pending.removeFirst(min(state.inFlight, state.pending.count))
                    state.failures = 0
                    state.retryAfter = 0
                } else {
                    state.failures = min(state.failures + 1, 8)
                    let wait = min(30.0, pow(2.0, Double(state.failures)))
                    state.retryAfter = finished &+ UInt64(wait * 1_000_000_000)
                }
                state.inFlight = 0
                return (!ok && before == 0 && !state.stopped, ok && before > 0)
            }
            if firstFailure {
                let text = error.map { String(describing: $0) } ?? "no error"
                log.error("perf dashboard: post to \(target, privacy: .public) failed (\(text, privacy: .public), status \(status ?? 0)); retrying with a back-off")
            } else if recovered {
                log.notice("perf dashboard: posts to \(target, privacy: .public) go through again")
            }
        }
        if plainSocket {
            PerfDashboardPlainPost.send(body, to: endpoint, on: queue, done: done)
            return
        }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        session.dataTask(with: request) { _, response, error in
            done((response as? HTTPURLResponse)?.statusCode, error.map { $0 as NSError }.map { PerfDashboardPostError(domain: $0.domain, code: $0.code) })
        }.resume()
    }

    // MARK: Mach

    /// `phys_footprint` (what Xcode's memory gauge and jetsam count) and resident size, in bytes.
    static func memory() -> (footprint: UInt64, resident: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (UInt64(info.phys_footprint), UInt64(info.resident_size))
    }

    /// The process's CPU use as Xcode's gauge counts it (the sum of every thread's `cpu_usage`, 100 per
    /// core) and its thread count.
    static func threadUsage() -> (percent: Double, count: Int) {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return (0, 0) }
        var total = 0.0
        for index in 0..<Int(count) {
            let thread = list[index]
            if let info = basicInfo(of: thread), info.flags & TH_FLAGS_IDLE == 0 {
                total += Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100
            }
            mach_port_deallocate(mach_task_self_, thread)
        }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride))
        return (total, Int(count))
    }

    /// User plus system CPU time `thread` has used, in seconds.
    static func cpuSeconds(of thread: thread_act_t) -> Double? {
        guard let info = basicInfo(of: thread) else { return nil }
        func seconds(_ value: time_value_t) -> Double { Double(value.seconds) + Double(value.microseconds) / 1_000_000 }
        return seconds(info.user_time) + seconds(info.system_time)
    }

    private static func basicInfo(of thread: thread_act_t) -> thread_basic_info? {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info : nil
    }
}
#endif
