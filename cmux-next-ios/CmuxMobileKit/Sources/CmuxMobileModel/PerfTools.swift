// DEBUG and Demo builds only: what Settings > Developer > Performance shows and starts.
#if DEBUG
import Foundation
import Observation

/// The performance monitor and the Workspaces stress bench, as Settings and the dashboard see
/// them: whether the monitor runs, where its dashboard server answers, the bench in progress and
/// the last run's numbers. The work itself is CmuxMobileShell's (`PerfMonitor`, `PerfServer`,
/// `WorkspacesStressBench`), which sets the closures here at launch; Settings only calls them.
@MainActor
@Observable
public final class PerfTools {
    public static let shared = PerfTools()

    /// The fake Mac the stress bench lists its workspaces under. It joins the active team only
    /// while a bench runs, and is never dialed, saved in the launch snapshot or shown after.
    public static let benchMacID = "perf-bench-mac"

    /// The switch that keeps the monitor and its server on across launches (`perf.monitor`).
    public static let switchName = "perf.monitor"

    /// One load the bench puts on the Workspaces list: a fake busy Mac through the real live path
    /// (`LiveFloodRig`).
    public struct Load: Identifiable, Equatable, Sendable, Codable {
        public var id: String
        public var title: String
        /// Workspaces the fake Mac lists at the start.
        public var rows: Int
        /// Working agents among them: their titles change `titleHz` times a second each.
        public var agents: Int
        public var titleHz: Double
        /// A new workspace every this many seconds (0: none).
        public var addEvery: Double
        /// An idle workspace closes, and one moves, every this many seconds (0: never).
        public var closeEvery: Double
        public var moveEvery: Double
        /// This many title changes at once every 5 s (0: none).
        public var burst: Int
        /// The bench scrolls the list itself (flings down and up) instead of waiting for a finger.
        public var autoScroll: Bool
        /// Stops by itself after this many seconds (0: runs until stopped).
        public var seconds: Double
        /// The fake Mac answers its list in pages of this many rows, each after this many seconds
        /// (the real daemon's 64 KiB pages hold about 14 rows; a relay answers one in tens of ms).
        public var pageRows = 14
        public var pageDelay = 0.02
        /// How the bench scrolls (`autoScroll`): `skim`, a reader's pace with rests; `hard`,
        /// flings at a finger's fastest with turns mid-flight and slow crawls across page starts;
        /// or `knob`, as a finger dragging the list's scroll indicator through the whole list.
        public var scrollStyle = "skim"
        /// The list shows every workspace at once for the run, as it did before it showed them a
        /// page at a time (`WorkspacesListPages`): the two compared on one build.
        public var wholeList = false
        /// Tabs a workspace of the fake Mac: 1, or 4 over two panes (the usual shape of one in use).
        public var tabs = 1
        /// Rows of the bench's Mac the list is asked to reveal, by the number in their title, one
        /// every `revealEvery` seconds from the start: Reveal in Workspaces List, as a workspace's
        /// tab menu asks for it (`AppStore.requestReveal`), so a row far outside the pages the list
        /// holds can be asked for on an iPhone, where the list is under the workspace's page.
        public var reveals: [Int] = []
        public static let revealEvery: Double = 10

        public init(id: String, title: String, rows: Int, agents: Int, titleHz: Double = 3, addEvery: Double = 2,
                    closeEvery: Double = 0, moveEvery: Double = 0, burst: Int = 0, autoScroll: Bool = false, seconds: Double = 0) {
            self.id = id
            self.title = title
            self.rows = rows
            self.agents = agents
            self.titleHz = titleHz
            self.addEvery = addEvery
            self.closeEvery = closeEvery
            self.moveEvery = moveEvery
            self.burst = burst
            self.autoScroll = autoScroll
            self.seconds = seconds
        }

        /// One line for a menu or a log.
        public var summary: String {
            "\(rows) rows, \(agents) busy at \(titleHz.formatted()) Hz"
                + (addEvery > 0 ? ", +1 every \(addEvery.formatted()) s" : "")
                + (closeEvery > 0 ? ", -1 every \(closeEvery.formatted()) s" : "")
                + (moveEvery > 0 ? ", move every \(moveEvery.formatted()) s" : "")
                + (burst > 0 ? ", bursts of \(burst)" : "")
                + (tabs > 1 ? ", \(tabs) tabs a workspace" : "")
        }
    }

    /// The loads offered by name. `aziz` is his Mac on 2026-12-05 (the stress suite's pace: 545 rows,
    /// 40 agents, titles at 2 Hz, a new workspace a second); `worst` is the bound the list must hold.
    public static let presets: [Load] = [
        Load(id: "light", title: "Light", rows: 120, agents: 8, titleHz: 2, addEvery: 5),
        Load(id: "aziz", title: "Aziz's Mac", rows: 545, agents: 40, titleHz: 2, addEvery: 1, closeEvery: 3, moveEvery: 4),
        Load(id: "heavy", title: "Heavy", rows: 2_000, agents: 200, titleHz: 3, addEvery: 1, closeEvery: 2, moveEvery: 2, burst: 100),
        Load(id: "worst", title: "Worst case", rows: 10_000, agents: 500, titleHz: 3, addEvery: 0.5, closeEvery: 1, moveEvery: 1, burst: 300),
        Load(id: "static-10k", title: "10,000 still rows", rows: 10_000, agents: 1, titleHz: 0.2, addEvery: 0),
    ]

    /// The monitor samples the app and the server answers the dashboard.
    public private(set) var monitoring = false
    /// Where the dashboard server answers (`http://ADDRESS:PORT`), one per address of this iPhone.
    public private(set) var addresses: [String] = []
    /// The load in progress.
    public private(set) var running: Load?
    /// The last second's numbers, as one line.
    public private(set) var latest = ""
    /// The last finished run, one line per number.
    public private(set) var lastResult: [String] = []

    /// Set by CmuxMobileShell at launch.
    @ObservationIgnored public var onMonitoring: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onStart: (@MainActor (Load) -> Void)?
    @ObservationIgnored public var onStop: (@MainActor () -> Void)?
    /// A `cmux-dev://stress` or `cmux-dev://perf` link: its host and its query.
    @ObservationIgnored public var onLink: (@MainActor (String, [String: String]) -> Void)? {
        didSet {
            guard let onLink, let pending else { return }
            self.pending = nil
            onLink(pending.host, pending.query)
        }
    }
    /// The monitor's recording as one JSON document (what the dashboard's first read gets: ten
    /// minutes of samples, the events, and every cause of a held main thread with its stack),
    /// for Settings' Share row: a phone hands it over as a file, with no browser open on a Mac
    /// beside it. Nil while the monitor is off. Set by CmuxMobileShell at launch.
    @ObservationIgnored public var onRecording: (@MainActor () -> Data?)?
    /// A link that opened the app: it waits for the shell.
    @ObservationIgnored private var pending: (host: String, query: [String: String])?

    /// Whether the switch is on.
    public static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        DevSwitches.named(switchName)?.current(in: defaults) == "on"
    }

    public func setMonitoring(_ on: Bool) { onMonitoring?(on) }
    public func start(_ load: Load) { onStart?(load) }
    public func stop() { onStop?() }
    public func recording() -> Data? { onRecording?() }

    /// The shared recording's file name: when it was taken, to the second, so one is told from
    /// the next and can be put beside a screen recording of the same minute.
    public nonisolated static func recordingFileName(at date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "cmux-performance-%04d%02d%02d-%02d%02d%02d.json", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
                      parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
    public func open(host: String, query: [String: String]) {
        if let onLink { onLink(host, query) } else { pending = (host, query) }
    }

    // What CmuxMobileShell reports back.

    public func noteMonitoring(_ on: Bool, addresses: [String]) {
        if monitoring != on { monitoring = on }
        if self.addresses != addresses { self.addresses = addresses }
    }

    public func noteRunning(_ load: Load?) {
        if running != load { running = load }
    }

    public func noteLatest(_ line: String) {
        if latest != line { latest = line }
    }

    public func noteResult(_ lines: [String]) {
        lastResult = lines
    }
}
#endif
