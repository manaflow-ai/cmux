// DEBUG and Demo builds only: the Workspaces stress bench (Settings > Developer > Performance).
#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileLive
import CmuxMobileModel
import CmuxMobileWorkspaces
import UIKit

/// One finished bench run: what the monitor measured from its start to its stop.
struct PerfRun: Codable, Equatable, Sendable, Identifiable {
    struct Verdict: Codable, Equatable, Sendable {
        var name: String
        var pass: Bool
        var text: String
    }

    var id: String
    var preset: String
    var title: String
    var load: String
    var autoScroll: Bool
    /// The bench scrolled hard (flings, turns, crawls) instead of skimming (nil in an older run).
    var hardScroll: Bool?
    /// The list showed every workspace at once (nil in a run saved before the list had pages).
    var wholeList: Bool?
    var startedAt: Double
    var seconds: Double
    var rowsStart = 0
    var rowsEnd = 0
    var cpuAvg: Double = 0
    var cpuMax: Double = 0
    var cpuMainAvg: Double = 0
    var memStartMB: Double = 0
    var memPeakMB: Double = 0
    var memEndMB: Double = 0
    var availMinMB: Double = 0
    var fpsAvg: Double = 0
    var fpsMin: Double = 0
    var hitchAvg: Double = 0
    var hitchMax: Double = 0
    var worstFrameMs: Double = 0
    var stalls = 0
    var stallMs: Double = 0
    var shifts = 0
    var maxShift: Double = 0
    /// Changes of the list's pages, and scrolls that reached the end of the rows held before the
    /// next page came.
    var pageChanges: Int? = nil
    var pageWalls: Int? = nil
    /// The Mac's events that waited for the phone: the most at once, and over the last seconds.
    var backlogMax: Int? = nil
    var backlogEnd: Int? = nil
    var appliesPerSecond: Double = 0
    var applyAvgMs: Double = 0
    var applyMaxMs: Double = 0
    var writeToApplyP95: Double = 0
    var thermalMax = 0
    /// Seconds of the run the list was on screen (the list's numbers count only those).
    var shownSeconds = 0
    /// From the start to the list's first rows, and to its whole list (-1: it never came).
    var firstRowsMs: Double = -1
    var wholeListMs: Double = -1
    var verdicts: [Verdict] = []

    /// The bars a run is held to. They are the bench's own, written here so a number has a reading.
    enum Bar {
        /// The row being read moved without the finger.
        static let shiftPoints = 0.5
        /// Time past one frame of every late frame, per second (Apple calls over 10 a critical hitch rate).
        static let hitchMsPerSecond = 10.0
        static let worstFrameMs = 100.0
        /// The whole process, as a percent of one core, averaged over the run.
        static let cpuAverage = 80.0
        /// How long a change waits for the list to show it (p95).
        static let writeToApplyMs = 250.0
        /// From asking for the list to its first rows on screen.
        static let firstRowsMs = 1000.0
        /// The Mac's events waiting for the phone, at the end of a run: a title for each working
        /// agent and as many again of the rest. More, and the list shows the Mac as it was.
        static func backlog(agents: Int) -> Int { agents * 2 + 100 }
    }

    init(id: String, load: PerfTools.Load, startedAt: Double, seconds: Double, samples: [PerfSample],
         firstRowsMs: Double? = nil, wholeListMs: Double? = nil) {
        self.firstRowsMs = (firstRowsMs ?? -1).rounded()
        self.wholeListMs = (wholeListMs ?? -1).rounded()
        self.id = id
        preset = load.id
        title = load.title
        self.load = load.summary
        autoScroll = load.autoScroll
        hardScroll = load.autoScroll && load.scrollStyle == "hard"
        wholeList = load.wholeList
        self.startedAt = startedAt
        self.seconds = (seconds * 10).rounded() / 10
        guard let first = samples.first, let last = samples.last else {
            verdicts = [Verdict(name: "Measured", pass: false, text: "The run ended before its first second.")]
            return
        }
        func mean(_ values: [Double]) -> Double {
            values.isEmpty ? 0 : (values.reduce(0, +) / Double(values.count) * 10).rounded() / 10
        }
        let shown = samples.filter(\.listShown)
        shownSeconds = shown.count
        rowsStart = first.rows
        rowsEnd = last.rows
        cpuAvg = mean(samples.map(\.cpu))
        cpuMax = samples.map(\.cpu).max() ?? 0
        cpuMainAvg = mean(samples.map(\.cpuMain))
        memStartMB = first.memMB
        memPeakMB = samples.map(\.memMB).max() ?? 0
        memEndMB = last.memMB
        availMinMB = samples.map(\.availMB).min() ?? 0
        fpsAvg = mean(samples.map(\.fps))
        fpsMin = samples.map(\.fps).min() ?? 0
        hitchAvg = mean(samples.map(\.hitchMs))
        hitchMax = samples.map(\.hitchMs).max() ?? 0
        worstFrameMs = samples.map(\.worstFrameMs).max() ?? 0
        stalls = samples.reduce(0) { $0 + $1.stalls }
        stallMs = (samples.reduce(0) { $0 + $1.stallMs } * 10).rounded() / 10
        shifts = shown.reduce(0) { $0 + $1.shifts }
        maxShift = shown.map(\.maxShift).max() ?? 0
        let walls = shown.reduce(0) { $0 + $1.walls }
        let turned = shown.reduce(0) { $0 + $1.pages }
        pageWalls = walls
        pageChanges = turned
        let waiting = samples.map(\.backlog)
        let most = waiting.max() ?? 0
        let lately = waiting.suffix(10).sorted()
        let atEnd = lately.isEmpty ? 0 : lately[lately.count / 2]
        backlogMax = most
        backlogEnd = atEnd
        let applies = shown.reduce(0) { $0 + $1.applies }
        appliesPerSecond = shown.isEmpty ? 0 : (Double(applies) / Double(shown.count) * 10).rounded() / 10
        applyAvgMs = applies == 0 ? 0 : (shown.reduce(0) { $0 + $1.applyMs } / Double(applies) * 100).rounded() / 100
        applyMaxMs = shown.map(\.applyMaxMs).max() ?? 0
        writeToApplyP95 = shown.map(\.writeToApplyP95).max() ?? 0
        thermalMax = samples.map(\.thermal).max() ?? 0

        let listSeen = !shown.isEmpty
        verdicts = [
            Verdict(name: "No layout shift", pass: listSeen && maxShift <= Bar.shiftPoints,
                    text: !listSeen ? "The Workspaces list was never on screen."
                        : shifts == 0 ? "The row being read never moved by itself." : "\(shifts) frames moved it, the most \(maxShift) pt."),
            Verdict(name: "Smooth frames", pass: hitchAvg <= Bar.hitchMsPerSecond,
                    text: "\(hitchAvg) ms of late frames a second (bar \(Bar.hitchMsPerSecond.formatted())), the worst second \(hitchMax)."),
            Verdict(name: "No long freeze", pass: worstFrameMs <= Bar.worstFrameMs,
                    text: "Longest frame \(worstFrameMs) ms (bar \(Bar.worstFrameMs.formatted())); \(stalls) main-thread stalls over 25 ms."),
            Verdict(name: "CPU held", pass: cpuAvg <= Bar.cpuAverage,
                    text: "\(cpuAvg)% of one core on average (bar \(Bar.cpuAverage.formatted())), peak \(cpuMax)%; the main thread \(cpuMainAvg)%."),
            Verdict(name: "Memory held", pass: availMinMB <= 0 || availMinMB >= memPeakMB,
                    text: "\(memStartMB) MB at the start, peak \(memPeakMB), \(memEndMB) at the end; iOS left \(availMinMB) MB at the least."),
            Verdict(name: "Pages in at once", pass: self.firstRowsMs >= 0 && self.firstRowsMs <= Bar.firstRowsMs,
                    text: self.firstRowsMs < 0 ? "The list never arrived."
                        : "First rows after \(Int(self.firstRowsMs)) ms (bar \(Bar.firstRowsMs.formatted())); "
                        + (self.wholeListMs < 0 ? "the whole list was still being read at the end."
                            : "all \(load.rows) rows after \(Int(self.wholeListMs)) ms, in pages of \(load.pageRows).")),
            Verdict(name: "Pages ahead of the scroll", pass: listSeen && walls == 0,
                    text: !listSeen ? "The Workspaces list was never on screen."
                        : load.wholeList ? "Every workspace was in the list at once: no pages to wait for."
                        : walls == 0 ? "\(turned) changes of pages; the scroll never reached the end of the rows held."
                        : "\(walls) times the scroll reached the end of the rows held before the next page came (\(turned) changes of pages)."),
            Verdict(name: "Data keeps up", pass: atEnd <= Bar.backlog(agents: load.agents),
                    text: "\(atEnd) of the Mac's events waited for the phone at the end (bar \(Bar.backlog(agents: load.agents))), \(most) at the most."),
            Verdict(name: "List keeps up", pass: listSeen && writeToApplyP95 <= Bar.writeToApplyMs,
                    text: "A change waited at most \(writeToApplyP95) ms (p95) for the list (bar \(Bar.writeToApplyMs.formatted())); \(appliesPerSecond) applies a second, \(applyAvgMs) ms each."),
        ]
    }

    /// The run as lines, for Settings.
    var lines: [String] {
        ["\(title): \(load), \(seconds.formatted()) s" + (autoScroll ? hardScroll == true ? ", scrolled hard by the bench" : ", scrolled by the bench" : "")
            + (wholeList == true ? ", every workspace in the list at once" : "")]
            + verdicts.map { "\($0.pass ? "PASS" : "FAIL")  \($0.name): \($0.text)" }
    }
}

/// Puts a load on the Workspaces list at any time, in the app as it is: a fake busy Mac
/// (`LiveFloodRig`: only the daemon is faked, the phone's live path is the production code) joins
/// the active team, the list shows that Mac alone, and the performance monitor measures it. Stop
/// takes the Mac and its rows out and puts the list's Mac filter back.
@MainActor
final class WorkspacesStressBench {
    static let macID = PerfTools.benchMacID

    private let shell: ShellModel
    private let monitor: PerfMonitor
    private(set) var load: PerfTools.Load?
    private(set) var runID = ""
    private(set) var startedAt: Double = 0
    private var startedUptime: TimeInterval = 0
    private var startSeq = 0
    private var rig: LiveFloodRig?
    private var teamID: String?
    private var scroller: PerfAutoScroller?
    private var timer: Task<Void, Never>?
    private var revealer: Task<Void, Never>?
    private var keeping = false
    private var serial = 0
    /// The last start or stop asked for: each waits for the one before it, so a stop still taking
    /// its Mac out never runs under the next start.
    private var last: Task<Void, Never>?
    /// A run ended (by its timer, or stopped).
    var onEnd: ((PerfRun) -> Void)?

    init(shell: ShellModel, monitor: PerfMonitor) {
        self.shell = shell
        self.monitor = monitor
    }

    var elapsed: Double { load == nil ? 0 : ProcessInfo.processInfo.systemUptime - startedUptime }

    /// Runs `work` after every start and stop asked for before it.
    private func inTurn<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T {
        let before = last
        let task = Task { @MainActor in
            await before?.value
            return await work()
        }
        last = Task { _ = await task.value }
        return await task.value
    }

    /// Starts `load` (ending the one in progress). Nil, or why it could not start.
    func start(_ load: PerfTools.Load) async -> String? {
        await inTurn { await self.begin(load) }
    }

    /// Ends the run and takes the bench's Mac out. The run's numbers, when one was in progress.
    @discardableResult
    func stop() async -> PerfRun? {
        await inTurn { await self.end() }
    }

    private func begin(_ load: PerfTools.Load) async -> String? {
        if self.load != nil { _ = await end() }
        let store = shell.store
        guard let team = store.activeTeam else { return "No team to list the bench's Mac in. Sign in, or turn on Mock data, first." }
        serial += 1
        let serial = serial
        self.load = load
        runID = "\(load.id)-\(Int(Date().timeIntervalSince1970))"
        teamID = team.id

        // The bench's Mac: listed, shown alone, and live as a linked Mac is. The list's Mac filter
        // shows it without storing it: an app killed mid-run comes back with the person's own.
        keeping = true
        WorkspacesListPages.benchShowsAll = load.wholeList
        addMac()
        keep(serial)
        shell.macFilter.show(.mac(Self.macID), in: team.id)
        store.macConnection[Self.macID] = .connected
        store.handleMacData(.connecting, macID: Self.macID)
        var flood = LiveFloodRig.Load(workspaces: load.agents, rows: load.rows, titleHz: load.titleHz, addEvery: load.addEvery,
                                      notifyEvery: 0, burst: load.burst, closeEvery: load.closeEvery, moveEvery: load.moveEvery,
                                      pageRows: load.pageRows, pageDelay: load.pageDelay)
        flood.tabs = load.tabs
        let rig = LiveFloodRig(store: store, feedStore: FeedStore(items: []), macID: Self.macID, load: flood, list: "workspaces")
        // The Mac is live from its first rows, as a linked Mac is: its list pages in on screen.
        rig.onList = { [weak self] count in
            guard let self, self.serial == serial else { return }
            store.handleMacData(.received(count: count), macID: Self.macID)
        }
        self.rig = rig
        shell.tab = .workspaces
        // The run starts with the list's first read: its pages coming in are part of what is measured.
        monitor.start()
        monitor.resetWatch()
        startSeq = monitor.seq
        startedAt = Date().timeIntervalSince1970
        startedUptime = ProcessInfo.processInfo.systemUptime
        await rig.start()
        guard self.serial == serial else { return nil }
        monitor.bench = { [weak self] in
            guard let self, let rig = self.rig else { return nil }
            return (runID, rig.lastSecond.writes, rig.lastSecond.p95, rig.backlog)
        }
        monitor.event("bench", detail: "start \(load.title): \(load.summary)" + (load.seconds > 0 ? ", \(load.seconds.formatted()) s" : ""))
        if load.autoScroll {
            monitor.codeScrolls = true
            let scroller = PerfAutoScroller(hard: load.scrollStyle == "hard", knob: load.scrollStyle == "knob")
            scroller.start()
            self.scroller = scroller
        }
        if !load.reveals.isEmpty {
            // Reveal in Workspaces List for the bench's own rows, through the store, as the tab menu asks.
            revealer = Task { @MainActor [weak self] in
                for row in load.reveals {
                    try? await Task.sleep(for: .seconds(PerfTools.Load.revealEvery))
                    guard !Task.isCancelled, let self, self.serial == serial else { return }
                    let found = store.workspaces.first { $0.macID == Self.macID && $0.title.hasPrefix("Agent \(row):") }
                    monitor.event("bench", detail: "reveal row \(row)" + (found == nil ? ": not in the list" : ""))
                    if let found { store.requestReveal(found.id) }
                }
            }
        }
        if load.seconds > 0 {
            timer = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(load.seconds))
                guard !Task.isCancelled, let self, self.serial == serial else { return }
                timer = nil
                // Its own run only: a start asked for meanwhile is not the one to end.
                _ = await inTurn { await self.end(only: serial) }
            }
        }
        return nil
    }

    /// `only`: the run to end; a later one stays.
    private func end(only run: Int? = nil) async -> PerfRun? {
        guard let load, run == nil || run == serial else { return nil }
        self.load = nil
        serial += 1
        timer?.cancel()
        timer = nil
        revealer?.cancel()
        revealer = nil
        scroller?.stop()
        scroller = nil
        monitor.codeScrolls = false
        let seconds = ProcessInfo.processInfo.systemUptime - startedUptime
        let run = PerfRun(id: runID, load: load, startedAt: startedAt, seconds: seconds,
                          samples: monitor.samples.filter { $0.seq > startSeq },
                          firstRowsMs: rig?.firstRowsAfter.map { $0 * 1000 }, wholeListMs: rig?.wholeListAfter.map { $0 * 1000 })
        monitor.bench = nil
        monitor.event("bench", detail: "stop \(load.title): " + run.verdicts.map { "\($0.name) \($0.pass ? "pass" : "FAIL")" }.joined(separator: ", "))

        let rig = rig
        self.rig = nil
        await rig?.stop()
        // The Mac and everything of it leave the store, and the list shows what it showed before.
        keeping = false
        WorkspacesListPages.benchShowsAll = false
        let store = shell.store
        store.replaceWorkspaces(macID: Self.macID, with: [])
        store.macData[Self.macID] = nil
        store.macConnection[Self.macID] = nil
        if let teamID {
            if let team = store.teams.first(where: { $0.id == teamID }) {
                store.setMacs(team.macs.filter { $0.id != Self.macID }, teamID: teamID)
            }
            shell.macFilter.show(nil, in: teamID)
        }
        teamID = nil
        onEnd?(run)
        return run
    }

    private func addMac() {
        guard let teamID, let team = shell.store.teams.first(where: { $0.id == teamID }),
              !team.macs.contains(where: { $0.id == Self.macID }) else { return }
        shell.store.setMacs(team.macs + [MacDevice(id: Self.macID, name: "Stress Bench", isOnline: true)], teamID: teamID)
    }

    /// The team's Macs are replaced whole when a real Mac's presence changes: the bench's Mac goes
    /// back in while a run is in progress.
    /// A run whose team is no longer the one shown (a sign-out, another team picked) ends.
    private func keep(_ serial: Int) {
        guard keeping, self.serial == serial else { return }
        withObservationTracking {
            _ = shell.store.teams
            _ = shell.store.activeTeamID
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.keeping, self.serial == serial else { return }
                guard self.shell.store.activeTeamID == self.teamID else {
                    _ = await self.inTurn { await self.end(only: serial) }
                    return
                }
                self.addMac()
                self.keep(serial)
            }
        }
    }
}

/// Scrolls the Workspaces list. `skim`: as a reader skimming it does, three seconds of travel,
/// two seconds parked (where a layout shift shows), turning at the ends. `hard`: what a list of
/// pages has to survive, in legs (`hardLegs`): flings at a finger's fastest across several pages,
/// turns mid-flight with no rest, and slow crawls back across a page's start. `knob`: as a finger
/// on the list's scroll indicator (`knobLegs`). A finger on the list takes over; the scroller goes
/// on when it lets go.
@MainActor
final class PerfAutoScroller: NSObject {
    static let speed: CGFloat = 2400
    static let travel: CFTimeInterval = 3
    static let park: CFTimeInterval = 2

    /// One leg of the hard scroll: points a second (down the list positive), for how long, and
    /// the rest after it.
    struct Leg {
        var speed: CGFloat
        var seconds: CFTimeInterval
        var rest: CFTimeInterval
    }

    /// Down further than up each round, so the rounds work their way through the whole list (and
    /// back, mirrored, once they reach its end). A hard fling leaves the finger at about 8,000
    /// to 20,000 pt/s.
    static let hardLegs: [Leg] = [
        Leg(speed: 3000, seconds: 2, rest: 0.6),
        Leg(speed: 12000, seconds: 3, rest: 0.6),
        Leg(speed: -8000, seconds: 1.5, rest: 0),
        Leg(speed: 8000, seconds: 1, rest: 0),
        Leg(speed: -16000, seconds: 3, rest: 1),
        Leg(speed: -1200, seconds: 4, rest: 1.5),
        Leg(speed: 20000, seconds: 2, rest: 0.5),
        Leg(speed: -600, seconds: 3, rest: 2),
    ]

    /// The finger on the scroll indicator, in legs: the places of the whole list (0 its top, 1 its
    /// end) it moves between, and for how long. A slow drag through the whole list, a fast one
    /// back, jumps from end to end, and a slow wobble across the middle's pages.
    static let knobLegs: [(from: CGFloat, to: CGFloat, seconds: CFTimeInterval)] = [
        (0, 1, 6), (1, 1, 1), (1, 0, 1.2), (0, 0, 0.6),
        (0.1, 0.1, 0.7), (0.9, 0.9, 0.7), (0.35, 0.35, 0.7), (0.65, 0.65, 0.7),
        (0.5, 0.52, 1.5), (0.52, 0.48, 1.5), (0.48, 0.5, 1), (0.5, 0, 3),
    ]

    private let hard: Bool
    private let knob: Bool
    private var knobLeg = 0
    private var knobLegBegan: CFTimeInterval = 0
    private var link: CADisplayLink?
    private var direction: CGFloat = 1
    private var last: CFTimeInterval?
    private var parkedUntil: CFTimeInterval = 0
    private var travelUntil: CFTimeInterval = 0
    private var leg = 0
    private var legEnds: CFTimeInterval = 0
    private var round = 0
    /// Every this many rounds of the hard scroll, the list is sent to its top as a tap on the
    /// status bar sends it (from wherever the rounds have taken it, pages down).
    static let topEvery = 3
    /// Since when the hard scroll has stood at an end of the rows (nothing more came: the list's own end).
    private var stoodSince: CFTimeInterval?

    init(hard: Bool = false, knob: Bool = false) {
        self.hard = hard
        self.knob = knob
    }

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        guard let list = ListApplyProbe.shared.listView["workspaces"]?() as? UIScrollView, list.window != nil,
              !list.isTracking, !list.isDecelerating else {
            last = nil
            return
        }
        defer { last = now }
        guard let last, now >= parkedUntil else { return }
        // A scroll from code shows no scroll indicator, and a finger's does: twice a second the
        // list shows its own, so a recording of a run has where it stood.
        // Before each showing, where the last one left the indicator is noted, with the list's
        // place among all its rows (the monitor's "knob" events: drawn against where it should be).
        if Int(now * 2) != Int(last * 2) {
            if let drawn = ListApplyProbe.shared.indicator["workspaces"]?() { ListApplyProbe.shared.onIndicator?("workspaces", drawn) }
            list.flashScrollIndicators()
        }
        if knob { return knobTick(now) }
        let top = -list.adjustedContentInset.top
        let bottom = max(top, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom)
        let step = CGFloat(min(now - last, 0.05))
        if hard {
            hardTick(list, now: now, step: step, top: top, bottom: bottom)
            return
        }
        if travelUntil <= parkedUntil { travelUntil = now + Self.travel }
        var y = list.contentOffset.y + direction * Self.speed * step
        var parks = now >= travelUntil
        if y >= bottom {
            y = bottom
            direction = -1
            parks = true
        } else if y <= top {
            y = top
            direction = 1
            parks = true
        }
        if abs(y - list.contentOffset.y) > 0.01 { list.setContentOffset(CGPoint(x: list.contentOffset.x, y: y), animated: false) }
        if parks { parkedUntil = now + Self.park }
    }

    /// Sends the list where a finger on its scroll indicator would have it now (`knobLegs`).
    private func knobTick(_ now: CFTimeInterval) {
        if knobLegBegan == 0 { knobLegBegan = now }
        if now - knobLegBegan >= Self.knobLegs[knobLeg].seconds {
            knobLeg = (knobLeg + 1) % Self.knobLegs.count
            knobLegBegan = now
        }
        let leg = Self.knobLegs[knobLeg]
        let done = CGFloat(min(1, (now - knobLegBegan) / leg.seconds))
        ListApplyProbe.shared.seek["workspaces"]?(leg.from + (leg.to - leg.from) * done)
    }

    private func hardTick(_ list: UIScrollView, now: CFTimeInterval, step: CGFloat, top: CGFloat, bottom: CGFloat) {
        if legEnds == 0 { legEnds = now + Self.hardLegs[leg].seconds }
        let current = Self.hardLegs[leg]
        let y = min(bottom, max(top, list.contentOffset.y + direction * current.speed * step))
        if abs(y - list.contentOffset.y) > 0.01 {
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: y), animated: false)
            stoodSince = nil
        } else if direction * current.speed > 0 ? y >= bottom : y <= top {
            // At an end of the rows held: a page on its way moves it; half a second with none is
            // the list's own end, and the rounds turn to work their way back.
            if let stoodSince {
                if now - stoodSince > 0.5 {
                    direction = -direction
                    self.stoodSince = nil
                }
            } else {
                stoodSince = now
            }
        }
        guard now >= legEnds else { return }
        leg = (leg + 1) % Self.hardLegs.count
        parkedUntil = now + current.rest
        if leg == 0 {
            round += 1
            if round % Self.topEvery == 0 {
                toTop(list)
                direction = 1
                parkedUntil = now + 3
            }
        }
        legEnds = parkedUntil + Self.hardLegs[leg].seconds
    }

    /// As a tap on the status bar: UIKit asks the list's delegate, and scrolls to the top itself
    /// unless the list says it goes there its own way (a window of pages further down).
    private func toTop(_ list: UIScrollView) {
        guard list.delegate?.scrollViewShouldScrollToTop?(list) ?? true else { return }
        list.setContentOffset(CGPoint(x: list.contentOffset.x, y: -list.adjustedContentInset.top), animated: true)
    }
}
#endif
