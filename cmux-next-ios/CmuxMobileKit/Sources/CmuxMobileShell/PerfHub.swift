// DEBUG and Demo builds only: the performance tools' wiring (Settings > Developer > Performance).
#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import CmuxMobileLive
import CmuxMobileModel
import UIKit

/// What the dashboard reads beside the samples: the phone, the build, the loads on offer, the
/// bench in progress and the runs so far.
struct PerfState: Codable, Sendable {
    /// One value per launch of the app.
    var boot: String
    var device: String
    var system: String
    var app: String
    var monitoring: Bool
    var presets: [PerfTools.Load]
    var running: PerfTools.Load?
    var runID: String
    var elapsed: Double
    var sampleSeq: Int
    var eventSeq: Int
    var runs: [PerfRun]
    var error: String?
}

/// Owns the performance monitor, its dashboard server and the Workspaces stress bench, and
/// answers every way of driving them: Settings > Developer > Performance (`PerfTools`), the
/// dashboard's buttons, the link `cmux-dev://stress?preset=NAME` (`&seconds=60`, `&scroll=1`,
/// `?stop=1`) and `cmux-dev://perf?on=1`, and the Darwin notifications
/// `dev.cmux.mobile.rig.perf.start.NAME` and `dev.cmux.mobile.rig.perf.stop`.
@MainActor
final class PerfHub {
    private(set) static var shared: PerfHub?
    static let runLimit = 20

    private let shell: ShellModel
    private let monitor: PerfMonitor
    private let bench: WorkspacesStressBench
    private var server: PerfServer?
    private var port: UInt16?
    private var runs: [PerfRun] = []
    private var observers: [NSObjectProtocol] = []
    /// A list rig launched from the environment measures with the same single-slot probes: the
    /// monitor stays off under one, whatever the switch says.
    private var rigged = false
    /// This launch, for the dashboard: a page left open across a relaunch starts its numbers again.
    private let boot = UUID().uuidString

    /// Called once the shell is up (`ShellView`'s launch task).
    static func attach(_ shell: ShellModel) {
        guard shared == nil else { return }
        let hub = PerfHub(shell: shell)
        shared = hub
        hub.wire()
    }

    private init(shell: ShellModel) {
        self.shell = shell
        monitor = PerfMonitor(store: shell.store)
        bench = WorkspacesStressBench(shell: shell, monitor: monitor)
        runs = Self.loadRuns()
    }

    private func wire() {
        let tools = PerfTools.shared
        tools.onMonitoring = { [weak self] on in
            UserDefaults.standard.set(on ? "on" : "off", forKey: DevSwitches.key(PerfTools.switchName))
            self?.setMonitoring(on)
        }
        tools.onStart = { [weak self] load in Task { await self?.start(load) } }
        tools.onStop = { [weak self] in Task { await self?.stop() } }
        tools.onLink = { [weak self] host, query in self?.open(host: host, query: query) }
        tools.onRecording = { [weak self] in self?.recording() }
        tools.noteResult(runs.first?.lines ?? [])

        monitor.onSample = { [weak self] sample in self?.sampled(sample) }
        bench.onEnd = { [weak self] run in self?.ended(run) }

        RigSignals.observe("perf.stop") { [weak self] in Task { await self?.stop() } }
        for preset in PerfTools.presets {
            RigSignals.observe("perf.start.\(preset.id)") { [weak self] in Task { await self?.start(preset) } }
        }

        let center = NotificationCenter.default
        observers = [
            // The listener does not outlive the app's time in the background.
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if self?.monitor.isRunning == true { self?.server?.start() } }
            },
            // The dashboard answers only while the app is in front: no socket is left open behind it.
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.server?.stop() }
            },
            // The switch flipped elsewhere (Developer > Switches, `cmux-dev://switch`, switch.sh).
            center.addObserver(forName: UserDefaults.didChangeNotification, object: UserDefaults.standard, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.rigged, self.bench.load == nil, PerfTools.enabled() != self.monitor.isRunning else { return }
                    self.setMonitoring(PerfTools.enabled())
                }
            },
        ]
        let settings = ListStressSettings.shared
        rigged = settings.screen != nil || ProcessInfo.processInfo.environment["CMUX_MOBILE_LIST_VOLATILITY"]?.isEmpty == false
        if PerfTools.enabled(), !rigged { setMonitoring(true) }
    }

    // MARK: Monitor and server

    private func setMonitoring(_ on: Bool) {
        if on {
            monitor.start()
            if server == nil {
                server = PerfServer(
                    handler: { request in await PerfHub.shared?.answer(request) ?? .status(503, "stopped") },
                    onPort: { port in PerfHub.shared?.listening(on: port) })
            }
            server?.start()
        } else {
            server?.stop()
            monitor.stop()
            port = nil
        }
        publish()
    }

    private func listening(on port: UInt16?) {
        self.port = port
        publish()
    }

    private func publish() {
        let addresses = port.map { port in PerfServer.addresses().map { "http://\($0):\(port)" } } ?? []
        PerfTools.shared.noteMonitoring(monitor.isRunning, addresses: addresses)
        if !monitor.isRunning { PerfTools.shared.noteLatest("") }
    }

    private func sampled(_ sample: PerfSample) {
        PerfTools.shared.noteLatest(
            "CPU \(Int(sample.cpu.rounded()))% (main \(Int(sample.cpuMain.rounded()))%)  \(Int(sample.memMB.rounded())) MB  "
                + "\(Int(sample.fps.rounded())) fps  hitch \(Int(sample.hitchMs.rounded())) ms/s  \(sample.rows) rows"
                + (sample.shifts > 0 ? "  SHIFT \(sample.maxShift) pt" : ""))
    }

    // MARK: Bench

    @discardableResult
    private func start(_ load: PerfTools.Load) async -> String? {
        // A bench needs the monitor; the server comes with it only when the switch is on.
        if !monitor.isRunning { monitor.start() }
        let error = await bench.start(load)
        PerfTools.shared.noteRunning(bench.load)
        if let error {
            PerfTools.shared.noteResult([error])
            // Nothing started: a monitor this start turned on with the switch off goes off again.
            if bench.load == nil, !PerfTools.enabled() { setMonitoring(false) }
        }
        publish()
        return error
    }

    private func stop() async {
        await bench.stop()
    }

    private func ended(_ run: PerfRun) {
        runs.insert(run, at: 0)
        if runs.count > Self.runLimit { runs.removeLast(runs.count - Self.runLimit) }
        Self.saveRuns(runs)
        PerfTools.shared.noteRunning(nil)
        PerfTools.shared.noteResult(run.lines)
        // A bench started with the switch off leaves nothing running behind it.
        if !PerfTools.enabled() { setMonitoring(false) }
    }

    /// `cmux-dev://stress?...` and `cmux-dev://perf?...`.
    private func open(host: String, query: [String: String]) {
        switch host {
        case "perf":
            if let on = query["on"] { PerfTools.shared.setMonitoring(on != "0") }
        case "stress":
            if query["stop"] != nil {
                Task { await stop() }
            } else if let load = Self.load(query) {
                Task { await start(load) }
            }
        default:
            break
        }
    }

    /// The named preset, with the query's own numbers over it (`rows`, `agents`, `hz`, `seconds`, `scroll`, `whole`;
    /// `add`, `close`, `move`: seconds between new, closed and moved workspaces, 0 for none, 0.05 at the least;
    /// `reveal`: rows of the bench's own to reveal in the list, at most 8, as `7000,20`).
    private static func load(_ query: [String: String]) -> PerfTools.Load? {
        guard var load = PerfTools.presets.first(where: { $0.id == query["preset"] ?? "aziz" }) else { return nil }
        if let rows = query["rows"].flatMap(Int.init), rows > 0 { load.rows = min(rows, 50_000) }
        if let agents = query["agents"].flatMap(Int.init), agents > 0 { load.agents = min(agents, load.rows) }
        if let hz = query["hz"].flatMap(Double.init), hz > 0 { load.titleHz = min(hz, 20) }
        if let seconds = query["seconds"].flatMap(Double.init), seconds >= 0 { load.seconds = min(seconds, 3600) }
        if let scroll = query["scroll"] {
            load.autoScroll = scroll != "0"
            load.scrollStyle = scroll == "hard" || scroll == "knob" ? scroll : "skim"
        }
        if let whole = query["whole"] { load.wholeList = whole != "0" }
        if let reveal = query["reveal"] { load.reveals = Array(reveal.split(separator: ",").compactMap { Int($0) }.prefix(8)) }
        if let tabs = query["tabs"].flatMap(Int.init) { load.tabs = min(max(tabs, 1), 4) }
        func every(_ name: String) -> Double? {
            query[name].flatMap(Double.init).flatMap { $0 >= 0 ? ($0 == 0 ? 0 : max($0, 0.05)) : nil }
        }
        if let add = every("add") { load.addEvery = add }
        if let close = every("close") { load.closeEvery = close }
        if let move = every("move") { load.moveEvery = move }
        load.agents = min(load.agents, load.rows)
        return load
    }

    // MARK: Dashboard

    private func state(error: String? = nil) -> PerfState {
        let device = UIDevice.current
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let info = Bundle.main.infoDictionary ?? [:]
        let app = "\(Bundle.main.bundleIdentifier ?? "app") \(info["CFBundleShortVersionString"] as? String ?? "") (\(info["CFBundleVersion"] as? String ?? ""))"
        return PerfState(boot: boot, device: model, system: "\(device.systemName) \(device.systemVersion)", app: app, monitoring: monitor.isRunning,
                         presets: PerfTools.presets, running: bench.load, runID: bench.load == nil ? "" : bench.runID,
                         elapsed: (bench.elapsed * 10).rounded() / 10, sampleSeq: monitor.seq, eventSeq: monitor.eventSeq, runs: runs,
                         error: error)
    }

    /// A list load with the numbers the dashboard draws worked out here.
    private struct ListLoadView: Encodable, Sendable {
        var load: WorkspaceListLoad
        init(_ load: WorkspaceListLoad) { self.load = load }
        enum Extra: String, CodingKey { case phases, pageCount, wireBytes, bytes, pageWaitMs, pageTransferMs, totalMs }
        func encode(to encoder: any Encoder) throws {
            try load.encode(to: encoder)
            var extra = encoder.container(keyedBy: Extra.self)
            try extra.encode(load.phases, forKey: .phases)
            try extra.encode(load.pageCount, forKey: .pageCount)
            try extra.encode(load.wireBytes, forKey: .wireBytes)
            try extra.encode(load.bytes, forKey: .bytes)
            try extra.encode(load.pageWaitMs, forKey: .pageWaitMs)
            try extra.encode(load.pageTransferMs, forKey: .pageTransferMs)
            try extra.encodeIfPresent(load.totalMs, forKey: .totalMs)
        }
    }

    private struct Page: Codable, Sendable {
        var state: PerfState
        var samples: [PerfSample]
        var events: [PerfEvent]
        var causes: [PerfCause]
        /// With `causes=N` only: the same holds by what began the work.
        var roots: [PerfCause] = []
    }

    private func answer(_ request: PerfServer.Request) async -> PerfServer.Reply {
        switch (request.method, request.path) {
        case ("GET", "/"), ("GET", "/index.html"):
            return .html(PerfDashboard.html)
        case ("GET", "/api/samples"):
            // A first read takes the last ten minutes; each later one, what came since.
            let since = request.query["since"].flatMap(Int.init) ?? max(0, monitor.seq - 600)
            let page = monitor.since(sample: since, event: request.query["events"].flatMap(Int.init) ?? 0)
            // `causes=N`: that many causes (a bench script adds up a whole run's); else the dashboard's table.
            let asked = request.query["causes"].flatMap(Int.init).map { min($0, PerfMonitor.causeLimit + 1) }
            return Self.encoded(Page(state: state(), samples: page.samples, events: page.events,
                                     causes: asked.map { monitor.topCauses($0) } ?? monitor.topCauses,
                                     roots: asked.map { monitor.topRoots($0) } ?? []))
        case ("GET", "/api/state"):
            return Self.encoded(state())
        case ("POST", "/api/bench/start"):
            guard let load = Self.load(request.query) else { return .status(404, "no such preset") }
            let error = await start(load)
            return Self.encoded(state(error: error))
        case ("POST", "/api/bench/stop"):
            await stop()
            return Self.encoded(state())
        case ("GET", "/api/listloads"):
            // Each Mac's last Workspaces list loads, phase by phase (`WorkspaceListLoad`), newest last.
            return Self.encoded(WorkspaceListLoadRecorder.shared.loads().map(ListLoadView.init))
        case ("POST", "/api/disk/bench"):
            // Both ways of keeping the Macs' rows on disk, timed on this device, off the main thread.
            let results = await WorkspaceRowDiskBench.run(rows: request.query["rows"].flatMap(Int.init) ?? 10_000)
            return Self.encoded(results)
        case ("POST", "/api/disk/cache"):
            // The launch cache's round trip on a scratch copy: saves, then read as the next launch reads it.
            guard var result = await WorkspaceRowDiskBench.launchCache(rows: request.query["rows"].flatMap(Int.init) ?? 5_000) else {
                return .status(500, "the scratch cache could not be read back")
            }
            // And workspaces whose tabs leave memory and are read back, through the store the list uses.
            result.contents = await WorkspaceRowDiskBench.contents()
            return Self.encoded(result)
        default:
            return .status(404, "not found")
        }
    }

    /// What the monitor holds as one JSON document, for Settings' Share row: the answer to a
    /// first `/api/samples?causes=200` (ten minutes of samples, the events, every cause and root).
    private func recording() -> Data? {
        guard monitor.isRunning else { return nil }
        let page = monitor.since(sample: max(0, monitor.seq - 600), event: 0)
        return try? JSONEncoder().encode(Page(state: state(), samples: page.samples, events: page.events,
                                              causes: monitor.topCauses(PerfMonitor.causeLimit),
                                              roots: monitor.topRoots(PerfMonitor.causeLimit)))
    }

    private static func encoded(_ value: some Encodable & Sendable) -> PerfServer.Reply {
        .encode { (try? JSONEncoder().encode(value)) ?? Data("{}".utf8) }
    }

    // MARK: Runs kept across launches

    private static var runsFile: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("perf/runs.json")
    }

    private static func loadRuns() -> [PerfRun] {
        guard let file = runsFile, let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([PerfRun].self, from: data)) ?? []
    }

    private static func saveRuns(_ runs: [PerfRun]) {
        guard let file = runsFile, let data = try? JSONEncoder().encode(runs) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
#endif
