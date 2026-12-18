// DEBUG and Demo builds only: the Workspaces volatility bench (verify/volatility/README.md).
#if os(iOS) && DEBUG
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileModel
import Darwin
import Observation
import OSLog
import QuartzCore
import UIKit

/// The Workspaces list under many coding agents at once: a replayed busy Mac
/// (`WorkspacesVolatility`, a deterministic event stream) or the stress-mock fleet writes the store
/// the way a Mac's publishes do, while this rig moves the list through a fixed script (parked
/// mid-list, a steady scroll, flings both ways, groups folded and opened, then a UI test's real
/// finger) and measures every display frame:
///
/// - stale frames: a row on screen still shows a value the store replaced before the last frame;
/// - placeholder frames: a row cell on screen with no value;
/// - receive → display: from a store write to the frame that shows the row's new value (an upper
///   bound: the display-link frame's target time);
/// - viewport drift: the row being read moving on screen other than as the list was moved, parked
///   (no motion) and scrolling (the rig's own steps, or a finger dragging);
/// - structure changes shown without animation (Reduce Motion counted on its own), reorders held
///   while moving, value redraws inside an animation;
/// - frame intervals (hitches), applies and their main-thread time, memory, disk reads and writes, CPU.
///
/// Launch environment: `CMUX_MOBILE_LIST_VOLATILITY=steady|heavy|burst|stress-mock`,
/// `CMUX_MOBILE_LIST_COUNT` (rows, default 545), `CMUX_MOBILE_VOLATILITY_SEED` (default 1),
/// `CMUX_MOBILE_VOLATILITY_CASE` (the result's name), `CMUX_MOBILE_VOLATILITY_FINGER=1` (wait for a UI
/// test's start and finger phases, `WorkspacesVolatilityUITests`), `CMUX_MOBILE_LIST_EXIT_WHEN_DONE=1`.
/// The result is one JSON object: the label of the invisible element "list.volatility", the file
/// `Library/Caches/volatility.json` and a `VOLATILITY result` log line. Each phase posts the Darwin
/// notification `dev.cmux.mobile.volatility.<phase>` (a UI test waits on them without polling the app).
@MainActor
final class WorkspacesVolatilityRig: NSObject {
    enum Source: Equatable {
        case replay(WorkspacesVolatility.Profile)
        /// `StressMockFleet` (`CMUX_MOBILE_STRESS_MOCK=N`) writes the store; the rig only measures.
        case stressMock
    }

    private let shell: ShellModel
    private let source: Source
    private let count: Int
    private let seed: UInt64
    private let caseName: String
    private let usesFinger: Bool
    private let exitsWhenDone: Bool
    /// `CMUX_MOBILE_VOLATILITY_FOLDED=1`: every other group starts folded.
    private let foldsAtStart = ProcessInfo.processInfo.environment["CMUX_MOBILE_VOLATILITY_FOLDED"] == "1"
    private let log = Logger(subsystem: "dev.cmux.mobile", category: "frames")

    private static var running: WorkspacesVolatilityRig?
    /// `StressMockPlan.prefix`: the stress fleet's rows.
    private static let stressPrefix = "ws-stress-"

    /// The bench this launch asks for, if any.
    static func configured(shell: ShellModel, environment: [String: String] = ProcessInfo.processInfo.environment)
        -> WorkspacesVolatilityRig? {
        guard let name = environment["CMUX_MOBILE_LIST_VOLATILITY"], !name.isEmpty else { return nil }
        let source: Source
        if name == "stress-mock" {
            source = .stressMock
        } else if let profile = WorkspacesVolatility.Profile(rawValue: name) {
            source = .replay(profile)
        } else {
            Logger(subsystem: "dev.cmux.mobile", category: "frames").error("VOLATILITY unknown profile \(name, privacy: .public)")
            return nil
        }
        let count = environment["CMUX_MOBILE_LIST_COUNT"].flatMap(Int.init) ?? 545
        let seed = environment["CMUX_MOBILE_VOLATILITY_SEED"].flatMap(UInt64.init) ?? 1
        return WorkspacesVolatilityRig(
            shell: shell, source: source, count: count, seed: seed,
            caseName: environment["CMUX_MOBILE_VOLATILITY_CASE"] ?? "\(name)-\(count)",
            usesFinger: environment["CMUX_MOBILE_VOLATILITY_FINGER"] == "1",
            exitsWhenDone: environment["CMUX_MOBILE_LIST_EXIT_WHEN_DONE"] == "1")
    }

    private init(shell: ShellModel, source: Source, count: Int, seed: UInt64, caseName: String, usesFinger: Bool,
                 exitsWhenDone: Bool) {
        self.shell = shell
        self.source = source
        self.count = count
        self.seed = seed
        self.caseName = caseName
        self.usesFinger = usesFinger
        self.exitsWhenDone = exitsWhenDone
    }

    /// Starts the bench; it runs on the main actor until it writes its result.
    func run() async {
        Self.running = self
        if usesFinger { listenForFinger() }
        Task { @MainActor in await self.script() }
    }

    // MARK: The script

    private var list: UICollectionView?
    private var label: UILabel?
    private var link: CADisplayLink?
    private var events: [String: Int] = [:]

    private func script() async {
        let store = shell.store
        if case .replay(let profile) = source {
            let feed = VolatilityFeed(profile: profile, count: count, seed: seed)
            store.workspaces = await feed.first()
            self.feed = feed
        } else {
            // The stress fleet seeds at launch: wait for its rows.
            for _ in 0..<100 where !store.workspaces.contains(where: { $0.id.hasPrefix(Self.stressPrefix) }) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard store.workspaces.contains(where: { $0.id.hasPrefix(Self.stressPrefix) }) else {
                finish(error: "no stress-mock rows: this build has no StressMockFleet, or CMUX_MOBILE_STRESS_MOCK is unset")
                return
            }
        }
        if foldsAtStart {
            // Every other group folded from the start (`-folded` cases).
            var seen: [String] = []
            for row in store.workspaces.sorted(by: { ($0.sidebarIndex ?? .max) < ($1.sidebarIndex ?? .max) }) {
                guard let group = row.group, !seen.contains(group.id) else { continue }
                seen.append(group.id)
                if seen.count % 2 == 1 { store.setGroupCollapsed(group.id, on: row.macID, true) }
            }
            events["foldedAtStart", default: 0] += (seen.count + 1) / 2
        }
        shell.tab = .workspaces
        for _ in 0..<100 where list == nil {
            try? await Task.sleep(for: .milliseconds(100))
            list = findList()
        }
        guard let list else {
            finish(error: "no Workspaces list on screen")
            return
        }
        installLabel(in: list)
        if usesFinger {
            // The UI test has dismissed what launch showed (the team chooser) and stopped querying.
            setStatus("waiting")
            await signal("volatility-start")
        }
        installHooks()
        startFrames()
        // At rest, nothing written: every row on screen must match the store (checks the check).
        await phase("rest", measured: false, seconds: 1.5)
        startFeed()
        await phase("warm", measured: false, seconds: 2)
        jump(toFraction: 0.5)
        await phase("parked", seconds: 8)
        await moving("scroll-down", .steady(speed: 900, seconds: 4))
        await moving("fling-down", .fling(velocity: 5000))
        await phase("settle", measured: false, seconds: 0.5)
        await moving("fling-up", .fling(velocity: -5000))
        await phase("parked-2", seconds: 3)
        // A tap on the status bar from far down the list, while the Mac keeps changing.
        jump(toFraction: 0.85)
        await phase("settle-2", measured: false, seconds: 0.5)
        await scrollToTop()
        jump(toFraction: 0.5)
        await phase("settle-3", measured: false, seconds: 0.5)
        await fold()
        if usesFinger {
            setStatus("finger-ready")
            await signal("volatility-finger-done", timeout: 120)
            end()
        }
        stopFeed()
        await phase("drain", measured: false, seconds: 1)
        finish(error: nil)
    }

    /// Holds the list still for `seconds` (the feed keeps writing).
    private func phase(_ name: String, measured: Bool = true, seconds: Double) async {
        begin(name, measured: measured)
        try? await Task.sleep(for: .seconds(seconds))
        end()
    }

    private enum Motion {
        case steady(speed: Double, seconds: Double)
        /// A coast from `velocity` (pt/s, + is down the list), slowing at UIScrollView's normal rate.
        case fling(velocity: Double)
    }

    private var motion: Motion?
    private var motionStart: CFTimeInterval?
    private var velocity: Double = 0
    private var motionDone: CheckedContinuation<Void, Never>?

    /// The rig moves the list itself; while it does, the list's rules see a moving list (as listperf's
    /// passes: code sets no dragging flag).
    private func moving(_ name: String, _ motion: Motion) async {
        begin(name, measured: true)
        ListApplyProbe.shared.codeDrivenScroll = true
        self.motion = motion
        motionStart = nil
        if case .fling(let v) = motion { velocity = v }
        await withCheckedContinuation { motionDone = $0 }
        ListApplyProbe.shared.codeDrivenScroll = false
        end()
    }

    /// A tap on the status bar, as UIKit handles it: the list's delegate is asked, then the list
    /// scrolls to its top with the system's animation. Measured until it rests there (3 s at most).
    private func scrollToTop() async {
        guard let list else { return }
        begin("to-top", measured: true)
        ListApplyProbe.shared.codeDrivenScroll = true
        if list.delegate?.scrollViewShouldScrollToTop?(list) ?? true {
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: -list.adjustedContentInset.top), animated: true)
        }
        toTopSince = CACurrentMediaTime()
        await withCheckedContinuation { toTopDone = $0 }
        ListApplyProbe.shared.codeDrivenScroll = false
        end()
    }

    private var toTopSince: CFTimeInterval?
    private var toTopDone: CheckedContinuation<Void, Never>?
    private var toTopRestFrames = 0

    /// While the list scrolls to its top: done after 3 frames resting there, or 3 s.
    private func watchToTop(_ list: UICollectionView, now: CFTimeInterval) {
        guard let since = toTopSince else { return }
        let atTop = abs(list.contentOffset.y + list.adjustedContentInset.top) < 0.5
        toTopRestFrames = atTop ? toTopRestFrames + 1 : 0
        guard toTopRestFrames >= 3 || now - since > 3 else { return }
        toTopSince = nil
        toTopRestFrames = 0
        toTopDone?.resume()
        toTopDone = nil
    }

    /// Folds the group just above the row being read and the one just below it, then opens both:
    /// the reader must not move.
    private func fold() async {
        begin("fold", measured: true)
        let store = shell.store
        let shown = ListApplyProbe.shared.shownRows["workspaces"]?() ?? []
        let readerID = (currentReader ?? shown.first?.id).map { String($0.dropFirst(3)) }
        let rows = store.workspaces.sorted { ($0.sidebarIndex ?? .max) < ($1.sidebarIndex ?? .max) }
        let readerIndex = readerID.flatMap { id in rows.firstIndex { $0.id == id } } ?? rows.count / 2
        let readerGroup = rows.indices.contains(readerIndex) ? rows[readerIndex].group?.id : nil
        var above: (String, String)?
        var below: (String, String)?
        for (index, row) in rows.enumerated() {
            guard let group = row.group, group.id != readerGroup else { continue }
            if index < readerIndex { above = (row.macID, group.id) } else if below == nil { below = (row.macID, group.id) }
        }
        let folded = [above, below].compactMap { $0 }
        for (macID, group) in folded { store.setGroupCollapsed(group, on: macID, true) }
        events["fold", default: 0] += folded.count
        try? await Task.sleep(for: .seconds(2.5))
        for (macID, group) in folded { store.setGroupCollapsed(group, on: macID, false) }
        events["open", default: 0] += folded.count
        try? await Task.sleep(for: .seconds(2.5))
        end()
    }

    // MARK: A UI test's finger

    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]
    private var arrived: Set<String> = []

    /// A UI test posts `volatility-start` once the list is up, then, at "finger-ready", `volatility-hold`
    /// (a finger held on the list), `volatility-fling` (real flings both ways) and `volatility-finger-done`.
    private func listenForFinger() {
        for name in ["volatility-start", "volatility-hold", "volatility-fling", "volatility-finger-done"] {
            RigSignals.observe(name) { [weak self] in self?.arrive(name) }
        }
    }

    private func arrive(_ name: String) {
        log.notice("VOLATILITY signal \(name, privacy: .public)")
        switch name {
        case "volatility-hold":
            end()
            begin("hold", measured: true)
        case "volatility-fling":
            end()
            begin("finger-fling", measured: true)
        default:
            break
        }
        arrived.insert(name)
        waiting.removeValue(forKey: name)?.resume()
    }

    /// Waits for a UI test's signal (at most `timeout` seconds).
    private func signal(_ name: String, timeout: Double = 180) async {
        guard !arrived.contains(name) else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            waiting[name] = done
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                self?.waiting.removeValue(forKey: name)?.resume()
            }
        }
    }

    // MARK: The feed

    private var feed: VolatilityFeed?
    private var feedTask: Task<Void, Never>?
    private var feeding = false
    private var lastRevision = 0

    private func startFeed() {
        feeding = true
        switch source {
        case .replay:
            guard let feed else { return }
            feedTask = Task { @MainActor [weak self] in
                let start = CACurrentMediaTime()
                var index = 0
                while !Task.isCancelled {
                    index += 1
                    let tick = await feed.next()
                    let wait = start + Double(index) / WorkspacesVolatility.ticksPerSecond - CACurrentMediaTime()
                    if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                    guard let self, self.feeding else { return }
                    self.write(tick)
                }
            }
        case .stressMock:
            lastRevision = shell.store.workspacesRevision
            observeStore()
        }
    }

    private func stopFeed() {
        feeding = false
        feedTask?.cancel()
    }

    private func write(_ tick: WorkspacesVolatility.Tick) {
        let store = shell.store
        let rigStart = CACurrentMediaTime()
        noteWrite(tick.rows, at: rigStart)
        record { $0.writes += tick.changed.count + tick.removed.count }
        let rigEnd = CACurrentMediaTime()
        record { $0.rigMs += (rigEnd - rigStart) * 1000 }
        let writeStart = CACurrentMediaTime()
        if let whole = tick.whole {
            store.replaceWorkspaces(macID: WorkspacesVolatility.macID, with: whole)
        } else if !tick.rows.isEmpty {
            store.updateWorkspaces(macID: WorkspacesVolatility.macID, rows: tick.rows)
        }
        let writeMs = (CACurrentMediaTime() - writeStart) * 1000
        record { ledger in
            ledger.stepMs["store.write", default: 0] += writeMs
            ledger.stepMaxMs["store.write"] = max(ledger.stepMaxMs["store.write"] ?? 0, writeMs)
        }
        for (kind, n) in tick.counts { events[kind.rawValue, default: 0] += n }
    }

    /// The stress-mock fleet's writes, seen from the store: which rows changed in place, and when.
    private func observeStore() {
        let store = shell.store
        withObservationTracking {
            _ = store.workspacesRevision
        } onChange: { [weak self] in
            let at = CACurrentMediaTime()
            Task { @MainActor in
                guard let self, self.feeding else { return }
                if let ids = store.rowsChanged(since: self.lastRevision) {
                    self.noteWrite(ids.filter { self.visible.contains($0) }.compactMap { store.workspace(id: $0) }, at: at)
                    self.record { $0.writes += ids.count }
                    self.events["rows", default: 0] += ids.count
                } else {
                    self.events["whole", default: 0] += 1
                }
                self.events["writes", default: 0] += 1
                self.lastRevision = store.workspacesRevision
                self.observeStore()
            }
        }
    }

    // MARK: Per-frame measure

    /// What one phase measured.
    private struct Ledger {
        var name: String
        var measured: Bool
        var started: CFTimeInterval
        var seconds: Double = 0
        var intervals: [Double] = []
        /// Each interval's late frames split by whose main-thread time they were: the UI test
        /// harness's (its library on the stack in half the frame's samples or more), or the app's.
        var harnessHitches = 0
        var appHitches = 0
        /// The main thread's sampled stacks in the app's own late frames (`ChiefBenchStackSampler`).
        var lateSamples: [UInt] = []
        var expected: Double = 1.0 / 60
        var frames = 0
        var staleFrames = 0
        var staleRows = 0
        var placeholderFrames = 0
        /// Frames whose Workspaces rows on screen were not in the Mac's sidebar order (two frames running).
        var orderFrames = 0
        var orderFramesMoving = 0
        var orderSamples = 0
        var latencies: [Double] = []
        var parked = Drift()
        var scrolling = Drift()
        /// The same, as drawn: every row on screen jumping together with no animation (`ListMotionAudit.wholeJump`).
        var drawnParked = Drift()
        var drawnScrolling = Drift()
        var structure = 0
        var structureAnimated = 0
        var structureUnanimated = 0
        var structureUnanimatedMoving = 0
        var structurePageMoves = 0
        var structureReduceMotion = 0
        var held = 0
        var valueRedraws = 0
        var valueAnimated = 0
        var cellAnimationFrames = 0
        /// `ListMotionAudit`: rows that moved, grew, appeared or went on screen with no animation.
        var motion: [String: Int] = [:]
        var motionMax: [String: Double] = [:]
        var motionFrames = 0
        /// Frames whose run-loop pass never reached its commit before the next frame (not judged).
        var motionUnmeasured = 0
        var motionExamples: [String] = []
        /// Rows read with a slide not begun in the presentation copy (drawn from its first value).
        var motionUnbegunRows = 0
        /// The first frames whose reader drifted: why the row moved (bench diagnosis).
        var driftExamples: [String] = []
        var drawnExamples: [String] = []
        /// Screens of rows the list faded from one set to another (a tap on the status bar).
        var crossfades = 0
        /// Main-thread ms by named step of a list update (`ListApplyProbe.phase`: `ws.inbox`,
        /// `ws.model`, `ws.cell`, `ws.plan`, `ws.ls.*`) and the store's own writes (`store.write`).
        var stepMs: [String: Double] = [:]
        var stepMaxMs: [String: Double] = [:]
        /// The list's named counts (`ListApplyProbe.count`: rows whose body ran, cells configured and
        /// measured): how much of the screen one update redraws.
        var counts: [String: Int] = [:]
        var applies = 0
        var applyMs: [Double] = []
        var writes = 0
        /// The rig's own main-thread time (its per-frame checks and its bookkeeping per write; not the
        /// store write itself, which is the app's): what the harness adds to every frame.
        var rigMs: Double = 0
        var memoryStart: Double = 0
        var memoryMax: Double = 0
        var memoryEnd: Double = 0
        var usageStart = Usage()
        var usageEnd = Usage()

        struct Drift {
            var samples = 0
            var shifted = 0
            var max: Double = 0
            mutating func add(_ shift: Double) {
                samples += 1
                if shift > shiftBar { shifted += 1 }
                max = Swift.max(max, shift)
            }
            mutating func merge(_ other: Drift) {
                samples += other.samples
                shifted += other.shifted
                max = Swift.max(max, other.max)
            }
            var json: [String: Any] { ["samples": samples, "shiftedFrames": shifted, "maxShiftPt": round1(max)] }
        }
    }


    private var phases: [Ledger] = []
    private var current: Ledger?
    private var restMismatches = 0

    private func begin(_ name: String, measured: Bool) {
        let memory = Usage.footprintMB()
        current = Ledger(name: name, measured: measured, started: CACurrentMediaTime(), memoryStart: memory, memoryMax: memory,
                         usageStart: Usage.now())
        setStatus(name)
    }

    private func end() {
        guard var ledger = current else { return }
        current = nil
        ledger.seconds = CACurrentMediaTime() - ledger.started
        ledger.memoryEnd = Usage.footprintMB()
        ledger.memoryMax = max(ledger.memoryMax, ledger.memoryEnd)
        ledger.usageEnd = Usage.now()
        phases.append(ledger)
    }

    private func record(_ change: (inout Ledger) -> Void) {
        guard current != nil else { return }
        change(&current!)
    }

    private func installHooks() {
        let probe = ListApplyProbe.shared
        probe.onApply = { [weak self] list in
            guard list == "workspaces" else { return }
            self?.appliesSinceFrame += 1
            self?.record { $0.applies += 1 }
        }
        probe.onApplyTime = { [weak self] list, ms in
            guard list == "workspaces" else { return }
            self?.record { $0.applyMs.append(ms) }
        }
        probe.onStructure = { [weak self] list, animated, _ in
            guard list == "workspaces", let self else { return }
            let moving = self.isMoving
            let pageMove = ListApplyProbe.shared.structureIsPageMove
            if animated {
                self.lastAnimatedStructure = CACurrentMediaTime()
                // Not the live structure's own applies: those draw a leaving row out with a copy
                // (`onLeaving`); UIKit's animated applies fade theirs out itself.
                if !WorkspacesLiveStructure.isOn { self.lastSystemAnimation = CACurrentMediaTime() }
            }
            self.record { ledger in
                ledger.structure += 1
                if animated {
                    ledger.structureAnimated += 1
                } else if UIAccessibility.isReduceMotionEnabled {
                    ledger.structureReduceMotion += 1
                } else if pageMove {
                    ledger.structurePageMoves += 1
                } else {
                    ledger.structureUnanimated += 1
                    if moving { ledger.structureUnanimatedMoving += 1 }
                }
            }
        }
        probe.onHeld = { [weak self] list in
            guard list == "workspaces" else { return }
            self?.record { $0.held += 1 }
        }
        probe.onPhase = { [weak self] name, ms in
            self?.record { ledger in
                ledger.stepMs[name, default: 0] += ms
                ledger.stepMaxMs[name] = max(ledger.stepMaxMs[name] ?? 0, ms)
            }
        }
        probe.onLeaving = { [weak self] list, id in
            guard list == "workspaces" else { return }
            self?.leavingSinceFrame.insert(id)
        }
        // Every row on screen changed under a picture of them that fades out: the frame of the
        // change is not judged (no row there popped or vanished on screen), and it is counted.
        probe.onCrossfade = { [weak self] list, _ in
            guard list == "workspaces", let self else { return }
            self.motionUnjudged = true
            self.record { $0.crossfades += 1 }
        }
        probe.onValues = { [weak self] list, ids, animated in
            guard list == "workspaces" else { return }
            self?.record { ledger in
                ledger.valueRedraws += ids.count
                if animated { ledger.valueAnimated += ids.count }
            }
        }
    }

    private var lastAnimatedStructure: CFTimeInterval = -.infinity
    /// This frame's expected move of the rows on screen and whether the list was being moved
    /// (`measureDrift`), for the drawn check in `measureMotion`; nil: not judged.
    private var driftExpected: (CGFloat, Bool)?
    private var lastSystemAnimation: CFTimeInterval = -.infinity
    /// Rows drawn out by a copy since the last frame (`ListApplyProbe.onLeaving`).
    private var leavingSinceFrame: Set<String> = []
    private var audit = ListMotionAudit()
    /// Rows on screen given a new look and not yet seen drawn with it: the earliest write each.
    private var pending: [String: CFTimeInterval] = [:]
    private var visible: Set<String> = []
    /// Rows on screen whose cell differed from the store last frame, with the store's look then.
    private var behind: [String: Face?] = [:]
    /// The store's look of the rows on screen, as of `storeRevision` (one scan of the store per revision).
    private var storeFaces: [String: Face] = [:]
    /// The store's Mac and sidebar index of the rows on screen (with `storeFaces`); a row whose Mac
    /// told no sidebar order (the stress mock's) has none.
    private var storeIndex: [String: SidebarPlace] = [:]
    private var storeRevision = -1
    private var orderWasOff = false
    private var lastStep: CGFloat?
    private var lastMemorySample: CFTimeInterval = 0

    /// What a row draws from its workspace: a change of anything else (its sidebar index, its group's
    /// fold) is not a value the person can see, so it is neither stale nor a latency sample.
    struct Face: Hashable {
        var title: String
        var branch: String?
        var directory: String
        var tabs: [WorkspaceTab]
        var isWorking: Bool
        var needsAttention: Bool
        var hasUnread: Bool
        var lastActivityAt: Date
        var hasActivityTime: Bool
        var icon: String?
        var colorHex: String?

        init(_ ws: Workspace) {
            title = ws.title
            branch = ws.branch
            directory = ws.directory
            tabs = ws.tabs
            isWorking = ws.isWorking
            needsAttention = ws.needsAttention
            hasUnread = ws.hasUnread
            lastActivityAt = ws.lastActivityAt
            hasActivityTime = ws.hasActivityTime
            icon = ws.icon
            colorHex = ws.colorHex
        }
    }

    /// The rig moved the list in the last frame, or a finger moves it.
    private var isMoving: Bool {
        if lastStep != nil || motion != nil || toTopSince != nil { return true }
        guard let list else { return false }
        return list.isTracking || list.isDragging || list.isDecelerating
    }

    /// `rows` were just written: each one on screen whose look changed starts a latency sample.
    private func noteWrite(_ rows: [Workspace], at time: CFTimeInterval) {
        for row in rows where visible.contains(row.id) && pending[row.id] == nil {
            if storeFaces[row.id] != Face(row) { pending[row.id] = time }
        }
    }

    /// The main thread's busy time: each run-loop pass from waking to sleeping again (all work,
    /// SwiftUI's passes and Core Animation's commits included, which no named step times). It ends
    /// in the last before-waiting observer, after the commit (order 2000000); before, it ended at
    /// order 0 and left the commit out.
    private var busyObserver: CFRunLoopObserver?
    private var wokeAt: CFTimeInterval?

    private func startBusyWatch() {
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, CFIndex.max) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .afterWaiting {
                    self.wokeAt = now
                } else if let woke = self.wokeAt {
                    self.wokeAt = nil
                    let ms = (now - woke) * 1000
                    self.record { ledger in
                        ledger.stepMs["main.busy", default: 0] += ms
                        ledger.stepMaxMs["main.busy"] = max(ledger.stepMaxMs["main.busy"] ?? 0, ms)
                    }
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        busyObserver = observer
    }

    /// The frame waiting for its commit: the interval before it, the expected interval, its time.
    private var pendingMeasure: (interval: CFTimeInterval?, expected: CFTimeInterval, now: CFTimeInterval)?
    private var commitObserver: CFRunLoopObserver?

    /// After the run loop's last work before it sleeps (Core Animation's own observer is order
    /// 2000000): the frame's measure commits what is pending and reads what the render server draws.
    private func startCommitWatch() {
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_001) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.measureCommitted() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        commitObserver = observer
    }

    private func measureCommitted() {
        // Once a frame: the frame's measure waits here.
        guard pendingMeasure != nil, list != nil else { return }
        // What this pass changed, committed now: UIKit's update cycle does not always commit in
        // the run loop's Core Animation observer, and a row read before its slide is committed is
        // drawn at its new place with no animation, for one frame, then back (the ±61.3 pt pairs
        // left on 2026-12-16 at ff085615). The flush commits what the pass would commit anyway;
        // its time is the commit's cost (layout, the SwiftUI rows' updates, display).
        let flushStart = CACurrentMediaTime()
        CATransaction.flush()
        let commitMs = (CACurrentMediaTime() - flushStart) * 1000
        record { ledger in
            ledger.stepMs["ca.commit", default: 0] += commitMs
            ledger.stepMaxMs["ca.commit"] = max(ledger.stepMaxMs["ca.commit"] ?? 0, commitMs)
        }
        guard let frame = pendingMeasure, let list else { return }
        pendingMeasure = nil
        let rigStart = CACurrentMediaTime()
        defer { record { $0.rigMs += (CACurrentMediaTime() - rigStart) * 1000 } }
        measureOrder(list)
        measureDrift(list)
        measureCellAnimations(list, now: frame.now)
        measureMotion(list, interval: frame.interval, expected: frame.expected)
    }

    /// The main thread's stacks, sampled every 2 ms while the rig measures: where a late frame's
    /// time went, and whether it was the UI test harness's (`ChiefBenchStackSampler`).
    private var sampler: ChiefBenchStackSampler?
    /// Addresses of late-frame samples kept per phase (about 4,000 samples of 24 frames).
    static let lateSamplesKept = 100_000

    private func startFrames() {
        // Counts only: `counting` would also move an apply's layout into its own timing.
        ListApplyProbe.shared.tallying = true
        _ = ListApplyProbe.shared.takeCounts()
        let sampler = ChiefBenchStackSampler()
        sampler.start()
        self.sampler = sampler
        startBusyWatch()
        startCommitWatch()
        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private var lastTimestamp: CFTimeInterval?
    private var lastInterval: CFTimeInterval?

    @objc private func frame(_ link: CADisplayLink) {
        guard let list else { return }
        let rigStart = CACurrentMediaTime()
        defer { record { $0.rigMs += (CACurrentMediaTime() - rigStart) * 1000 } }
        lastInterval = lastTimestamp.map { link.timestamp - $0 }
        let sampled = sampler?.takeFrame()
        let counts = ListApplyProbe.shared.takeCounts()
        if !counts.isEmpty { record { $0.counts.merge(counts, uniquingKeysWith: +) } }
        if let last = lastTimestamp {
            let interval = link.timestamp - last
            let expected = link.targetTimestamp - link.timestamp
            let late = interval > expected * 1.5 + 0.001
            let harness = (sampled?.harnessShare ?? 0) >= 0.5
            record { ledger in
                ledger.intervals.append(interval)
                ledger.expected = expected
                ledger.frames += 1
                guard late else { return }
                if harness {
                    ledger.harnessHitches += 1
                } else {
                    ledger.appHitches += 1
                    if let samples = sampled?.samples, ledger.lateSamples.count < Self.lateSamplesKept {
                        ledger.lateSamples += samples
                    }
                }
            }
        }
        lastTimestamp = link.timestamp
        measureValues(shownAt: link.targetTimestamp)
        // Where rows are is judged after this pass's Core Animation commit (`measureCommitted`):
        // an apply that ran earlier in the pass has moved its rows and attached their slides, but
        // until the commit the presentation layer reports the moved place, a jump the screen never
        // draws. A frame whose pass never reached the commit is not judged against the next.
        if pendingMeasure != nil {
            motionUnjudged = true
            record { $0.motionUnmeasured += 1 }
        }
        pendingMeasure = (lastInterval, link.targetTimestamp - link.timestamp, link.timestamp)
        if link.timestamp - lastMemorySample > 1 {
            lastMemorySample = link.timestamp
            let memory = Usage.footprintMB()
            record { $0.memoryMax = max($0.memoryMax, memory) }
        }
        step(link)
        watchToTop(list, now: link.timestamp)
    }

    /// Stale and placeholder frames, and receive → display. A cell is stale when it shows a look the
    /// store had already replaced a frame ago (one frame behind is the list's next apply, not stale).
    private func measureValues(shownAt: CFTimeInterval) {
        let store = shell.store
        let rows = ListApplyProbe.shared.shownRows["workspaces"]?() ?? []
        let ids = Set(rows.map { String($0.id.dropFirst(3)) })
        if store.workspacesRevision != storeRevision || !ids.isSubset(of: storeFaces.keys) {
            storeRevision = store.workspacesRevision
            storeFaces = [:]
            storeIndex = [:]
            for workspace in store.workspaces where ids.contains(workspace.id) {
                storeFaces[workspace.id] = Face(workspace)
                if let index = workspace.sidebarIndex { storeIndex[workspace.id] = SidebarPlace(mac: workspace.macID, index: index) }
            }
        }
        var stale = 0
        var placeholders = 0
        var seen: Set<String> = []
        for row in rows {
            let id = String(row.id.dropFirst(3))
            seen.insert(id)
            guard let workspace = row.value?.base as? Workspace else {
                placeholders += 1
                continue
            }
            let shown = Face(workspace)
            let latest = storeFaces[id]
            if shown == latest {
                behind[id] = nil
                if let written = pending.removeValue(forKey: id) {
                    record { $0.latencies.append((shownAt - written) * 1000) }
                }
            } else if let before = behind[id] {
                // Behind last frame too: fine only while it shows what the store had then.
                if shown != before { stale += 1 }
                behind[id] = .some(latest)
            } else {
                behind[id] = .some(latest)
            }
        }
        for id in Array(behind.keys) where !seen.contains(id) { behind[id] = nil }
        for id in Array(pending.keys) where !seen.contains(id) { pending[id] = nil }
        visible = seen
        if current?.name == "rest" { restMismatches += behind.count }
        record { ledger in
            if stale > 0 {
                ledger.staleFrames += 1
                ledger.staleRows += stale
            }
            if placeholders > 0 { ledger.placeholderFrames += 1 }
        }
    }

    /// Where a row sits in its Mac's sidebar. The list keeps each Mac's rows together, Macs in id
    /// order (`WorkspaceInbox.isNewer`).
    struct SidebarPlace: Comparable {
        var mac: String
        var index: Int
        static func < (a: Self, b: Self) -> Bool { (a.mac, a.index) < (b.mac, b.index) }
    }

    /// Order accuracy: the rows on screen below Needs You (the `recent` section) must be in the Mac's
    /// sidebar order, as the store has it now, and every one must still be on the Mac. Rows whose Mac
    /// told no order (the stress mock's: newest first) have no order to check. One frame of grace, as
    /// for values (a publish that lands mid-frame shows on the next).
    private func measureOrder(_ list: UICollectionView) {
        guard let source = list.dataSource as? UICollectionViewDiffableDataSource<String, String> else { return }
        var last: SidebarPlace?
        var off = false
        var any = false
        for path in list.indexPathsForVisibleItems.sorted() {
            guard source.sectionIdentifier(for: path.section) == "recent",
                  let item = source.itemIdentifier(for: path), item.hasPrefix("ws.") else { continue }
            let id = String(item.dropFirst(3))
            guard let place = storeIndex[id] else {
                if visible.contains(id), storeFaces[id] == nil {
                    // Drawn, but the Mac closed it.
                    any = true
                    off = true
                    break
                }
                continue
            }
            any = true
            if let last, place < last {
                off = true
                break
            }
            last = place
        }
        guard any else { return }
        let counted = off && orderWasOff
        orderWasOff = off
        let moving = isMoving
        record { ledger in
            ledger.orderSamples += 1
            if counted {
                ledger.orderFrames += 1
                if moving { ledger.orderFramesMoving += 1 }
            }
        }
    }

    /// A row cell's own frame animating with no animated structure change near it: a value change
    /// (a row growing or shrinking) shown with animation.
    private func measureCellAnimations(_ list: UICollectionView, now: CFTimeInterval) {
        guard now - lastAnimatedStructure > 0.6 else { return }
        // The list's own geometry animations (`live.*`: a row sliding to its new place, opening to
        // its new height) are the motion the strict check asks for, not a value shown animated.
        func animates(_ layer: CALayer) -> Bool { (layer.animationKeys() ?? []).contains { !$0.hasPrefix("live.") } }
        if list.visibleCells.contains(where: { animates($0.layer) || animates($0.contentView.layer) }) {
            record { $0.cellAnimationFrames += 1 }
        }
    }

    // MARK: Snaps, pops and vanishes

    /// Every row cell on screen as the render draws it this frame (`ListMotionAudit`): its top in
    /// the list's drawn bounds, its height and opacity, and which animations its layer runs.
    private func measureMotion(_ list: UICollectionView, interval: CFTimeInterval?, expected: CFTimeInterval) {
        guard let source = list.dataSource as? UICollectionViewDiffableDataSource<String, String> else { return }
        let listLayer = list.layer.presentation() ?? list.layer
        var rows: [ListMotionAudit.Row] = []
        lastMotionNotes = motionNotes
        motionNotes = [:]
        for path in list.indexPathsForVisibleItems {
            guard let id = source.itemIdentifier(for: path), let cell = list.cellForItem(at: path), !cell.isHidden else { continue }
            let layer = cell.layer.presentation() ?? cell.layer
            let keys = cell.layer.animationKeys() ?? []
            // A slide committed this pass but not begun in the app's presentation copy (its begin
            // time is still 0): the render server begins it at this commit's time, from its first
            // value, so the row is drawn there; the presentation copy draws it at its model place.
            var unbegun: CGFloat = 0
            // The same for a row opening or closing to its new height: drawn at its old height,
            // about its centre, until the resize begins.
            var unbegunHeight: CGFloat = 0
            var ages: [Double] = []
            for key in keys {
                if let size = cell.layer.animation(forKey: key) as? CABasicAnimation, size.keyPath == "bounds.size.height",
                   size.isAdditive, size.beginTime == 0, let from = size.fromValue as? CGFloat {
                    unbegunHeight += from
                }
                guard let move = cell.layer.animation(forKey: key) as? CABasicAnimation, move.keyPath == "position.y",
                      move.isAdditive, let from = move.fromValue as? CGFloat else { continue }
                if move.beginTime == 0 {
                    unbegun += from
                    ages.append(.nan)
                } else {
                    ages.append((CACurrentMediaTime() - move.beginTime) * 1000)
                }
            }
            if unbegun != 0 { record { $0.motionUnbegunRows += 1 } }
            // The exact curve (`ListMotionAudit.Curve`): the model top and each additive slide or
            // resize; any other animation of the place or size (UIKit's own) leaves it unread.
            var slides: [ListMotionAudit.Curve.Slide] = []
            var readable = true
            for key in keys {
                guard let animation = cell.layer.animation(forKey: key) else { continue }
                guard let basic = animation as? CABasicAnimation, let path = basic.keyPath else {
                    if animation is CAAnimationGroup { readable = false }
                    continue
                }
                let property: ListMotionAudit.Curve.Slide.Property?
                switch path {
                case "position.y": property = .place
                case "bounds.size.height": property = .height
                case "opacity", "zPosition": property = nil
                default:
                    if path.hasPrefix("position") || path.hasPrefix("bounds") || path.hasPrefix("transform") || path == "frame" { readable = false }
                    property = nil
                }
                guard let property else { continue }
                guard basic.isAdditive, let from = basic.fromValue as? CGFloat, (basic.toValue as? CGFloat) == 0 else {
                    readable = false
                    continue
                }
                var c: (Float, Float, Float, Float) = (0, 0, 1, 1)
                if let timing = basic.timingFunction {
                    var p1: [Float] = [0, 0], p2: [Float] = [0, 0]
                    timing.getControlPoint(at: 1, values: &p1)
                    timing.getControlPoint(at: 2, values: &p2)
                    c = (p1[0], p1[1], p2[0], p2[1])
                }
                slides.append(.init(property: property, from: from, begin: basic.beginTime == 0 ? nil : basic.beginTime,
                                    duration: basic.duration,
                                    control: (CGFloat(c.0), CGFloat(c.1), CGFloat(c.2), CGFloat(c.3))))
            }
            let curve = readable ? ListMotionAudit.Curve(model: cell.layer.frame.minY - list.bounds.minY, slides: slides) : nil
            let paths = keys.compactMap { (cell.layer.animation(forKey: $0) as? CAPropertyAnimation)?.keyPath }
                + keys.compactMap { cell.layer.animation(forKey: $0) is CAAnimationGroup ? "position" : nil }
            // What a finding's note says of the row (`MotionNote`), kept raw: formatted only for a
            // row in a finding, not for every row every frame (the rig's own time is the app's).
            motionNotes[id] = MotionNote(cell: ObjectIdentifier(cell).hashValue & 0x3ff,
                                         model: cell.layer.frame.minY - list.bounds.minY,
                                         lag: (list.layoutAttributesForItem(at: path)?.frame.minY).map { cell.layer.frame.minY - $0 } ?? .nan,
                                         applies: appliesSinceFrame, keys: keys, ages: ages)
            rows.append(ListMotionAudit.Row(
                id: id, top: layer.frame.minY + unbegun - unbegunHeight / 2 - listLayer.bounds.minY,
                height: layer.bounds.height + unbegunHeight, opacity: layer.opacity,
                movesAnimated: paths.contains { $0.hasPrefix("position") || $0.hasPrefix("transform") || $0 == "frame" },
                resizesAnimated: paths.contains { $0.hasPrefix("bounds") },
                fadesAnimated: paths.contains("opacity"), curve: curve))
        }
        // The copies that draw leaving rows out (their layers are named `live.copy.<row id>`), and
        // every other cell the list still draws: what fills the screen besides the rows above.
        var ghosts: [ListMotionAudit.Ghost] = []
        var otherCover: [(top: CGFloat, height: CGFloat)] = []
        let listed = Set(rows.map(\.id))
        for view in list.subviews where !view.isHidden {
            let layer = view.layer.presentation() ?? view.layer
            if let name = view.layer.name, name.hasPrefix("live.copy.") {
                // A slide or fade committed this pass and not begun: drawn at its first value.
                var unbegun: CGFloat = 0
                var opacity = layer.opacity
                for key in view.layer.animationKeys() ?? [] {
                    guard let basic = view.layer.animation(forKey: key) as? CABasicAnimation, basic.beginTime == 0 else { continue }
                    if basic.keyPath == "position", basic.isAdditive, let from = basic.fromValue as? CGPoint {
                        unbegun += from.y
                    } else if basic.keyPath == "opacity", let from = basic.fromValue as? Float {
                        opacity = basic.isAdditive ? opacity + from : from
                    }
                }
                ghosts.append(ListMotionAudit.Ghost(id: String(name.dropFirst("live.copy.".count)),
                                                    top: layer.frame.minY + unbegun - listLayer.bounds.minY, height: layer.bounds.height,
                                                    opacity: opacity))
            } else if let cell = view as? UICollectionViewCell {
                if let path = list.indexPath(for: cell), let id = source.itemIdentifier(for: path), listed.contains(id) { continue }
                otherCover.append((layer.frame.minY - listLayer.bounds.minY, layer.bounds.height))
            }
        }
        let appliesThisFrame = appliesSinceFrame
        appliesSinceFrame = 0
        let now = CACurrentMediaTime()
        // Not judged: a frame after a hitch (counted as one), a jump the rig made, the bars moving.
        let hitch = interval.map { $0 > expected * 1.5 + 0.001 } ?? true
        let judged = !hitch && !motionUnjudged && lastMotionInset == list.adjustedContentInset
        motionUnjudged = false
        lastMotionInset = list.adjustedContentInset
        let frame = ListMotionAudit.Frame(
            rows: rows, visibleTop: list.adjustedContentInset.top,
            visibleBottom: list.bounds.height - list.adjustedContentInset.bottom, leaving: leavingSinceFrame,
            systemAnimation: now - lastSystemAnimation < 0.4, judged: judged, time: now, ghosts: ghosts, otherCover: otherCover,
            offset: listLayer.bounds.minY)
        leavingSinceFrame = []
        var findings = audit.add(frame)
        // The viewport as drawn: how far every row jumped together, against how far the list was moved.
        if judged, let (expected, scrolling) = driftExpected, let jump = audit.wholeJump {
            let shift = Double(abs(jump - expected))
            let note = shift > shiftBar ? String(format: "%@ drawn %.1fpt expected %.1f by %@", current?.name ?? "-", Double(jump),
                                                      Double(expected), (ListApplyProbe.shared.applyPaths["workspaces"] ?? []).joined(separator: ";")) : nil
            record { ledger in
                if scrolling { ledger.drawnScrolling.add(shift) } else { ledger.drawnParked.add(shift) }
                if let note, ledger.drawnExamples.count < 12 { ledger.drawnExamples.append(note) }
            }
        }
        driftExpected = nil
        defer { ListApplyProbe.shared.applyPaths["workspaces"] = nil }
        guard !findings.isEmpty else { return }
        for index in findings.indices {
            let id = findings[index].id
            let before = lastMotionNotes[id]?.text ?? "-"
            switch findings[index].kind {
            case .vanish: findings[index].note = before
            case .ghostSnap, .overlap, .gap:
                // What the list held that frame: the applies since the last one, and the copies.
                findings[index].note += " a\(appliesThisFrame) copies " + ghosts.map {
                    String(format: "%@@%.1f+%.1f o%.2f", $0.id, Double($0.top), Double($0.height), Double($0.opacity))
                }.joined(separator: ",")
            default: findings[index].note = "\(before) > \(motionNotes[id]?.text ?? "-")"
            }
        }
        // A vanish says where its row went: gone from the list, or laid out where (its top on
        // screen) with its cell in what state, and the applies since the last frame.
        for index in findings.indices where findings[index].kind == .vanish {
            let id = findings[index].id
            var place = "gone"
            if let path = source.indexPath(for: id) {
                let laid = list.layoutAttributesForItem(at: path)?.frame
                place = String(format: "laid %.1f+%.1f", Double((laid?.minY ?? .nan) - list.bounds.minY), Double(laid?.height ?? .nan))
                if let cell = list.cellForItem(at: path) {
                    place += String(format: " cell %.1f%@ keys %@", Double(cell.frame.minY - list.bounds.minY), cell.isHidden ? " hidden" : "",
                                    (cell.layer.animationKeys() ?? []).joined(separator: ","))
                } else {
                    place += " no cell"
                }
            }
            findings[index].note += String(format: " > a%d %@ by %@", appliesThisFrame, place,
                                           (ListApplyProbe.shared.applyPaths["workspaces"] ?? []).joined(separator: ";"))
        }
        let phase = current?.name ?? "-"
        record { ledger in
            ledger.motionFrames += 1
            for finding in findings {
                let kind = finding.kind.rawValue
                ledger.motion[kind, default: 0] += 1
                ledger.motionMax[kind] = max(ledger.motionMax[kind] ?? 0, Double(abs(finding.points)))
                // Vanishes fill at most 24; the other kinds, rarer, up to 48 in all.
                if ledger.motionExamples.count < (finding.kind == .vanish ? 24 : 48) {
                    let note = finding.note.isEmpty ? "" : " [\(finding.note)]"
                    ledger.motionExamples.append("\(phase) \(kind) \(finding.id) \(round1(Double(finding.points)))pt\(note)")
                }
            }
        }
    }

    /// Workspaces applies since the last frame was measured (a snap's note).
    private var appliesSinceFrame = 0

    /// A row as one frame drew it, for a finding's note: its cell, its model top in the list's
    /// bounds, how far the cell sat from its laid-out place, the applies since the last frame, the
    /// layer's animation keys and each slide's age in ms (NaN: not begun).
    private struct MotionNote {
        var cell: Int
        var model: CGFloat
        var lag: CGFloat
        var applies: Int
        var keys: [String]
        var ages: [Double]

        var text: String {
            let whys = keys.map { $0.split(separator: ".").last.map(String.init) ?? $0 }.joined(separator: ",")
            let ages = ages.map { $0.isNaN ? "u" : String(format: "%.0f", $0) }.joined(separator: ",")
            return String(format: "c%03d m%.1f L%.1f a%d %@ t%@", cell, Double(model), Double(lag), applies, whys, ages)
        }
    }
    private var motionNotes: [String: MotionNote] = [:]
    private var lastMotionNotes: [String: MotionNote] = [:]

    /// The next frame is not judged (the rig moved the list at once).
    private var motionUnjudged = false
    private var lastMotionInset: UIEdgeInsets?

    // MARK: Viewport drift

    /// The rows around the one being read last frame (up to 3 above it, it, and up to 3 after it):
    /// where each was laid out (its top in content space) and the offset then. `readerAt` is the
    /// reader's place among them.
    private var anchorIDs: [String] = []
    private var readerAt = 0
    private var anchorY: [String: CGFloat] = [:]
    private var anchorOffset: CGFloat = 0
    private var currentReader: String?
    private var quiet = 0
    private var lastTranslation: CGFloat = 0
    private var lastPanState: UIGestureRecognizer.State = .possible
    private var lastInset: UIEdgeInsets?
    private var jumped = false
    /// Last frame's list was dragged past one of its ends.
    private var lastPastEdge = false

    /// How far the row being read moved on screen beyond what moved the list (the rig's step, or a
    /// finger's drag), each frame: the least of last frame's reader and the rows after it that are
    /// still listed and kept their order among the reader's neighbours, above and below (a row that
    /// itself left, into Needs You, broke its order with the rows above it and is not followed; the
    /// list keeps the next one in place). As `ListReaderWatch`, but from the visible rows alone (no
    /// copy of a 5,000-row snapshot each frame). Rows after the reader alone are not enough: a reader
    /// that jumps up into Needs You is still before them, so it looked kept and its jump counted as
    /// drift (14,845 pt in burst-545 on the 2026-12-04 baseline).
    private func measureDrift(_ list: UICollectionView) {
        guard let source = list.dataSource as? UICollectionViewDiffableDataSource<String, String> else { return }
        let offset = list.contentOffset.y
        let inset = list.adjustedContentInset
        let insetChanged = lastInset.map { $0 != inset } ?? false
        let pan = list.panGestureRecognizer
        let state = pan.state
        let translation = pan.translation(in: nil).y
        let pastEdge = offset < -inset.top - 0.5
            || offset > max(-inset.top, list.contentSize.height + inset.bottom - list.bounds.height) + 0.5
        defer { lastPastEdge = pastEdge }
        var expected: CGFloat?
        var scrolling = false
        if let step = lastStep {
            // The rig's own step since the last frame: the rows move up by it on screen.
            expected = -step
            scrolling = true
            quiet = 0
        } else if insetChanged || list.isDecelerating || jumped || toTopSince != nil {
            quiet = 0
        } else if state == .changed, lastPanState == .changed, !pastEdge, !lastPastEdge {
            // A drag past either end stretches: the list moves by a fraction of the finger's
            // travel (burst-40's 40 rows, 207 pt read as drift on 2026-12-16), so it is not judged.
            expected = translation - lastTranslation
            scrolling = true
            quiet = 0
        } else if state == .began || state == .changed || lastPanState == .began || lastPanState == .changed {
            quiet = 0
        } else {
            quiet += 1
            if quiet > 2 { expected = 0 }
        }
        jumped = false
        driftExpected = expected.map { ($0, scrolling) }
        lastTranslation = translation
        lastPanState = state
        lastInset = inset
        func laid(_ id: String) -> CGFloat? {
            guard let path = source.indexPath(for: id) else { return nil }
            return list.layoutAttributesForItem(at: path)?.frame.minY
        }
        if let expected, !anchorIDs.isEmpty {
            // Global places now: the rows that kept their order among the anchor's.
            var starts: [Int] = []
            var total = 0
            for section in 0..<list.numberOfSections {
                starts.append(total)
                total += list.numberOfItems(inSection: section)
            }
            let places: [Int?] = anchorIDs.map { id in
                source.indexPath(for: id).flatMap { starts.indices.contains($0.section) ? starts[$0.section] + $0.item : nil }
            }
            let kept = ListReaderWatch.keptOrder(places)
            // The least shift of the kept rows from the reader on. When the reader and the row after it
            // swap one place, either can be the kept one (a tie); the list keeps the one the Mac did not
            // move, so the other moved by one row (61.3 pt in burst-545 on the 2026-12-04 baseline). A
            // list that does drift moves every one of them, so it still counts.
            var least: Double?
            for (at, id) in anchorIDs.enumerated() where at >= readerAt && kept.contains(at) {
                guard let before = anchorY[id], let now = laid(id) else { continue }
                let moved = (now - offset) - (before - anchorOffset)
                least = min(least ?? .infinity, Double(abs(moved - expected)))
            }
            if let shift = least {
                let note = shift > 0.5 ? String(format: "%@ %@ %.1fpt expected %.1f offset %.1f of %.1f pan %ld by %@", current?.name ?? "-",
                                                 anchorIDs[readerAt], shift, Double(expected), Double(offset),
                                                 Double(list.contentSize.height), state.rawValue,
                                                 (ListApplyProbe.shared.applyPaths["workspaces"] ?? []).joined(separator: ";")) : nil
                record { ledger in
                    if scrolling { ledger.scrolling.add(shift) } else { ledger.parked.add(shift) }
                    if let note, ledger.driftExamples.count < 12 { ledger.driftExamples.append(note) }
                }
            }
        }
        // This frame's reader: the first row at least half below the top bars, the 3 rows before it
        // (above the bars, or Needs You's) and the 3 after it.
        anchorIDs = []
        anchorY = [:]
        anchorOffset = offset
        readerAt = 0
        currentReader = nil
        let top = offset + inset.top
        guard top > 0.5 else { return }
        var above: [(String, CGFloat)] = []
        var reader: Int?
        for path in list.indexPathsForVisibleItems.sorted() {
            guard let id = source.itemIdentifier(for: path), id.hasPrefix("ws."),
                  let frame = list.layoutAttributesForItem(at: path)?.frame else { continue }
            if reader == nil, frame.midY <= top {
                above.append((id, frame.minY))
                continue
            }
            if reader == nil {
                for (id, y) in above.suffix(3) {
                    anchorIDs.append(id)
                    anchorY[id] = y
                }
                reader = anchorIDs.count
            }
            anchorIDs.append(id)
            anchorY[id] = frame.minY
            if let reader, anchorIDs.count - reader == 4 { break }
        }
        guard let reader else {
            anchorIDs = []
            anchorY = [:]
            return
        }
        readerAt = reader
        currentReader = anchorIDs[reader]
    }

    // MARK: Moving the list

    private func jump(toFraction fraction: CGFloat) {
        guard let list else { return }
        let (top, bottom) = bounds(list)
        list.contentOffset.y = top + (bottom - top) * fraction
        jumped = true
        motionUnjudged = true
    }

    private func bounds(_ list: UIScrollView) -> (CGFloat, CGFloat) {
        let top = -list.adjustedContentInset.top
        return (top, max(top, list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom))
    }

    private var lastMotionFrame: CFTimeInterval?

    private func step(_ link: CADisplayLink) {
        lastStep = nil
        guard let motion, let list else {
            lastMotionFrame = nil
            return
        }
        // Time, not frames: a slow frame moves the list as far as a finger's fling would have gone
        // by then (UIScrollView's deceleration is in time too), so a list at 3 fps still flings in
        // about the same seconds as one at 120.
        let dt = min(0.5, lastMotionFrame.map { link.timestamp - $0 } ?? (link.targetTimestamp - link.timestamp))
        lastMotionFrame = link.timestamp
        if motionStart == nil { motionStart = link.timestamp }
        var delta: Double
        var done = false
        switch motion {
        case .steady(let speed, let seconds):
            delta = speed * dt
            done = link.timestamp - (motionStart ?? 0) >= seconds
        case .fling:
            delta = velocity * dt
            // UIScrollView.DecelerationRate.normal: 0.998 a millisecond.
            velocity *= pow(0.998, dt * 1000)
            done = abs(velocity) < 30
        }
        let (top, bottom) = bounds(list)
        let target = min(max(list.contentOffset.y + CGFloat(delta), top), bottom)
        if target <= top || target >= bottom { done = true }
        lastStep = target - list.contentOffset.y
        list.contentOffset.y = target
        if done {
            self.motion = nil
            lastMotionFrame = nil
            motionDone?.resume()
            motionDone = nil
        }
    }

    // MARK: Finding the list, the status element

    private func findList() -> UICollectionView? {
        let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        func walk(_ view: UIView) -> UICollectionView? {
            if let list = view as? UICollectionView, list.accessibilityIdentifier == "workspaces.list", list.window != nil {
                return list
            }
            for sub in view.subviews { if let found = walk(sub) { return found } }
            return nil
        }
        return window.flatMap(walk)
    }

    private func installLabel(in list: UICollectionView) {
        guard let window = list.window else { return }
        let label = UILabel(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
        label.isAccessibilityElement = true
        label.accessibilityIdentifier = "list.volatility"
        label.textColor = .clear
        label.isUserInteractionEnabled = false
        window.addSubview(label)
        self.label = label
    }

    private func setStatus(_ phase: String) {
        label?.accessibilityLabel = "phase=\(phase)"
        log.notice("VOLATILITY phase \(phase, privacy: .public)")
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("dev.cmux.mobile.volatility.\(phase)" as CFString), nil, nil, true)
    }

    // MARK: The result

    private func finish(error: String?) {
        link?.invalidate()
        _ = sampler?.stop()
        sampler = nil
        ListApplyProbe.shared.tallying = false
        if let busyObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), busyObserver, .commonModes) }
        if let commitObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), commitObserver, .commonModes) }
        stopFeed()
        ListApplyProbe.shared.codeDrivenScroll = false
        let probe = ListApplyProbe.shared
        probe.onApply = nil
        probe.onApplyTime = nil
        probe.onStructure = nil
        probe.onHeld = nil
        probe.onValues = nil
        probe.onLeaving = nil
        probe.onCrossfade = nil
        probe.onPhase = nil
        let result = json(error: error)
        let data = (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? "{}"
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        try? data.write(to: caches.appendingPathComponent("volatility.json"))
        label?.accessibilityLabel = text
        log.notice("VOLATILITY result \(text, privacy: .public)")
        setStatusNotification("done")
        Self.running = nil
        if exitsWhenDone { exit(0) }
    }

    private func setStatusNotification(_ phase: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("dev.cmux.mobile.volatility.\(phase)" as CFString), nil, nil, true)
    }

    private func json(error: String?) -> [String: Any] {
        let measured = phases.filter(\.measured)
        var result: [String: Any] = [
            "case": caseName, "rows": count, "seed": Int(seed),
            "reduceMotion": UIAccessibility.isReduceMotionEnabled,
            "system": UIDevice.current.systemVersion,
            "listSize": ["width": Int(list?.bounds.width ?? 0), "height": Int(list?.bounds.height ?? 0)],
            "events": events,
            "phases": phases.map { Self.json($0) },
            "total": Self.json(Self.merged(measured)),
            "sanity": ["restMismatches": restMismatches],
        ]
        switch source {
        case .replay(let profile):
            result["profile"] = profile.rawValue
            let rates = WorkspacesVolatility.Rates.of(profile)
            result["rates"] = Dictionary(uniqueKeysWithValues: rates.perSecond.map { ($0.key.rawValue, $0.value) })
            result["agents"] = rates.agents
        case .stressMock:
            result["profile"] = "stress-mock"
        }
        if let error { result["error"] = error }
        result["targets"] = targets(measured)
        return result
    }

    /// The measured phases as one ledger.
    private static func merged(_ ledgers: [Ledger]) -> Ledger {
        var total = Ledger(name: "total", measured: true, started: ledgers.first?.started ?? 0)
        for l in ledgers {
            total.seconds += l.seconds
            total.intervals += l.intervals
            total.harnessHitches += l.harnessHitches
            total.appHitches += l.appHitches
            if total.lateSamples.count < Self.lateSamplesKept { total.lateSamples += l.lateSamples }
            total.expected = l.expected
            total.frames += l.frames
            total.staleFrames += l.staleFrames
            total.staleRows += l.staleRows
            total.placeholderFrames += l.placeholderFrames
            total.orderFrames += l.orderFrames
            total.orderFramesMoving += l.orderFramesMoving
            total.orderSamples += l.orderSamples
            total.latencies += l.latencies
            total.parked.merge(l.parked)
            total.scrolling.merge(l.scrolling)
            total.drawnParked.merge(l.drawnParked)
            total.drawnScrolling.merge(l.drawnScrolling)
            total.drawnExamples += l.drawnExamples.prefix(max(0, 12 - total.drawnExamples.count))
            total.structure += l.structure
            total.structureAnimated += l.structureAnimated
            total.structureUnanimated += l.structureUnanimated
            total.structureUnanimatedMoving += l.structureUnanimatedMoving
            total.structurePageMoves += l.structurePageMoves
            total.structureReduceMotion += l.structureReduceMotion
            total.held += l.held
            total.valueRedraws += l.valueRedraws
            total.valueAnimated += l.valueAnimated
            total.cellAnimationFrames += l.cellAnimationFrames
            total.motion.merge(l.motion, uniquingKeysWith: +)
            total.motionMax.merge(l.motionMax, uniquingKeysWith: max)
            total.motionFrames += l.motionFrames
            total.motionUnmeasured += l.motionUnmeasured
            total.crossfades += l.crossfades
            total.motionUnbegunRows += l.motionUnbegunRows
            total.stepMs.merge(l.stepMs, uniquingKeysWith: +)
            total.stepMaxMs.merge(l.stepMaxMs, uniquingKeysWith: max)
            total.counts.merge(l.counts, uniquingKeysWith: +)
            total.motionExamples += l.motionExamples.prefix(max(0, 60 - total.motionExamples.count))
            total.driftExamples += l.driftExamples.prefix(max(0, 12 - total.driftExamples.count))
            total.applies += l.applies
            total.applyMs += l.applyMs
            total.writes += l.writes
            total.rigMs += l.rigMs
            total.memoryMax = max(total.memoryMax, l.memoryMax)
            total.usageEnd.diskRead += l.usageEnd.diskRead &- l.usageStart.diskRead
            total.usageEnd.diskWrite += l.usageEnd.diskWrite &- l.usageStart.diskWrite
            total.usageEnd.cpuNs += l.usageEnd.cpuNs &- l.usageStart.cpuNs
        }
        total.memoryStart = ledgers.first?.memoryStart ?? 0
        total.memoryEnd = ledgers.last?.memoryEnd ?? 0
        return total
    }

    /// Each metric against its target (cmux-next-ios/verify/volatility/README.md).
    private func targets(_ measured: [Ledger]) -> [[String: Any]] {
        let t = Self.merged(measured)
        let frameMs = t.expected * 1000
        let latency = Self.percentiles(t.latencies)
        let moving = measured.filter { ["scroll-down", "fling-down", "fling-up", "to-top", "finger-fling"].contains($0.name) }
        let flingHitch = Self.stats(moving.flatMap(\.intervals), expected: t.expected)?.hitchMsPerSecond ?? 0
        let all = Self.stats(t.intervals, expected: t.expected)
        let growth = t.memoryStart > 0 ? t.memoryMax / t.memoryStart - 1 : 0
        let apply = Self.percentiles(t.applyMs)
        func row(_ metric: String, _ target: String, _ value: Any, _ pass: Bool?) -> [String: Any] {
            ["metric": metric, "target": target, "value": value, "pass": pass.map { $0 as Any } ?? NSNull()]
        }
        let valueAnimated = t.valueAnimated + t.cellAnimationFrames
        return [
            row("stale frames", "0", t.staleFrames, t.staleFrames == 0),
            row("placeholder frames", "0", t.placeholderFrames, t.placeholderFrames == 0),
            row("order accuracy: frames off the Mac's sidebar order", "0", t.orderFrames,
                t.orderSamples > 0 ? t.orderFrames == 0 : nil),
            row("order accuracy: frames off while moving (held reorders)", "report", t.orderFramesMoving, nil),
            // As drawn: every row on screen jumping together with no animation, against how far the
            // list was moved. The gate. (Rows that slide a line because a row came above them on
            // screen, or because the list's end came up under them, move with an animation: no jump.)
            row("viewport jumps parked, as drawn: frames over 0.5 pt", "0", t.drawnParked.shifted,
                t.drawnParked.samples > 0 ? t.drawnParked.shifted == 0 : nil),
            row("viewport jumps parked, as drawn: max pt", "0", round1(t.drawnParked.max),
                t.drawnParked.samples > 0 ? t.drawnParked.max <= shiftBar : nil),
            row("viewport jumps scrolling, as drawn: frames over 0.5 pt", "0", t.drawnScrolling.shifted,
                t.drawnScrolling.samples > 0 ? t.drawnScrolling.shifted == 0 : nil),
            row("viewport jumps scrolling, as drawn: max pt", "0", round1(t.drawnScrolling.max),
                t.drawnScrolling.samples > 0 ? t.drawnScrolling.max <= shiftBar : nil),
            // In the layout: the row being read laid out elsewhere than the list was moved to,
            // animated or not. Reported: an animated move of it is judged by the rows above.
            row("layout shift of the row being read, parked: frames over 0.5 pt (animated or not)", "report", t.parked.shifted, nil),
            row("layout shift of the row being read, parked: max pt (animated or not)", "report", round1(t.parked.max), nil),
            row("layout shift of the row being read, scrolling: frames over 0.5 pt (animated or not)", "report", t.scrolling.shifted, nil),
            row("layout shift of the row being read, scrolling: max pt (animated or not)", "report", round1(t.scrolling.max), nil),
            row("receive to display p50 ms", "next frame (<= \(round1(frameMs * 2)) ms)", round1(latency.p50),
                latency.n > 0 ? latency.p50 <= frameMs * 2 + 0.5 : nil),
            row("receive to display p99 ms", "next frame (<= \(round1(frameMs * 2)) ms)", round1(latency.p99),
                latency.n > 0 ? latency.p99 <= frameMs * 2 + 0.5 : nil),
            row("structure changes shown without animation", "0 (Reduce Motion apart)", t.structureUnanimated, t.structureUnanimated == 0),
            row("structure changes under Reduce Motion (unanimated by design)", "report", t.structureReduceMotion, nil),
            row("page moves (rows far off screen came or went; unanimated by design)", "report", t.structurePageMoves, nil),
            row("value changes animated", "0", valueAnimated, valueAnimated == 0),
            row("hitches scrolling and flinging ms/s", "0", round1(flingHitch), moving.isEmpty ? nil : flingHitch == 0),
            row("hitches, every measured phase (frames over 1.5 frames)", "0", all?.hitches ?? 0, all.map { $0.hitches == 0 }),
            row("dropped frames, every measured phase", "0", all?.droppedFrames ?? 0, all.map { $0.droppedFrames == 0 }),
            row("worst frame ms", "<= 1.5 frames (\(round1(frameMs * 1.5)) ms)", round1(all?.maxMs ?? 0),
                all.map { $0.maxMs <= frameMs * 1.5 + 0.5 }),
            row("rows snapped on screen (moved with no animation)", "0", t.motion["snap", default: 0], t.motion["snap", default: 0] == 0),
            row("rows resized with no animation", "0", t.motion["resize", default: 0], t.motion["resize", default: 0] == 0),
            row("rows popped in with no fade", "0", t.motion["pop", default: 0], t.motion["pop", default: 0] == 0),
            row("rows vanished with no fade", "0", t.motion["vanish", default: 0], t.motion["vanish", default: 0] == 0),
            row("copies of leaving rows that jumped on screen", "0", t.motion["ghostSnap", default: 0], t.motion["ghostSnap", default: 0] == 0),
            row("copies of leaving rows drawn over a row at rest", "0", t.motion["overlap", default: 0], t.motion["overlap", default: 0] == 0),
            row("gaps opened between rows with nothing drawn", "0", t.motion["gap", default: 0], t.motion["gap", default: 0] == 0),
            row("main ms per apply p99", "< one frame (\(round1(frameMs)) ms)", round2(apply.p99), apply.n > 0 ? apply.p99 < frameMs : nil),
            row("memory growth over the run %", "<= 15", round1(growth * 100), growth <= 0.15),
            row("memory footprint max MB", "report", round1(t.memoryMax), nil),
            row("disk reads KB", "report", Int(Double(t.usageEnd.diskRead) / 1024), nil),
            row("disk writes KB", "report", Int(Double(t.usageEnd.diskWrite) / 1024), nil),
        ]
    }

    private static func json(_ l: Ledger) -> [String: Any] {
        let stats = stats(l.intervals, expected: l.expected)
        let latency = percentiles(l.latencies)
        let apply = percentiles(l.applyMs)
        let wall = max(l.seconds, 0.001)
        let cpu = Double(l.usageEnd.cpuNs &- l.usageStart.cpuNs) / 1e9
        return [
            "name": l.name, "measured": l.measured, "seconds": round1(l.seconds), "frames": l.frames,
            "frameMs": round1(l.expected * 1000),
            "hitchMsPerS": round1(stats?.hitchMsPerSecond ?? 0), "hitches": stats?.hitches ?? 0,
            "hitchesByWho": ["app": l.appHitches, "harness": l.harnessHitches],
            "lateStacks": ChiefBenchStackSampler.inclusive(l.lateSamples, top: 60).map { "\($0.samples) \($0.name)" },
            // The innermost frames of the app's late frames: where the time was spent itself.
            "lateLeaves": ChiefBenchStackSampler.folded(l.lateSamples, innermost: 5, top: 30).split(separator: "\n").map(String.init),
            "p99FrameMs": round1(stats?.p99Ms ?? 0), "worstFrameMs": round1(stats?.maxMs ?? 0),
            "staleFrames": l.staleFrames, "staleRows": l.staleRows, "placeholderFrames": l.placeholderFrames,
            "order": ["samples": l.orderSamples, "offFrames": l.orderFrames, "offWhileMoving": l.orderFramesMoving],
            "latencyMs": ["n": latency.n, "p50": round1(latency.p50), "p99": round1(latency.p99), "max": round1(latency.max)],
            "drift": ["parked": l.parked.json, "scrolling": l.scrolling.json, "examples": l.driftExamples,
                      "drawnParked": l.drawnParked.json, "drawnScrolling": l.drawnScrolling.json, "drawnExamples": l.drawnExamples],
            "structure": ["shown": l.structure, "animated": l.structureAnimated, "unanimated": l.structureUnanimated,
                          "unanimatedWhileMoving": l.structureUnanimatedMoving, "reduceMotion": l.structureReduceMotion,
                          "pageMoves": l.structurePageMoves,
                          "heldWhileMoving": l.held],
            "values": ["redrawn": l.valueRedraws, "animated": l.valueAnimated, "cellAnimationFrames": l.cellAnimationFrames],
            "motion": ["frames": l.motionFrames, "unmeasured": l.motionUnmeasured, "unbegun": l.motionUnbegunRows, "crossfades": l.crossfades, "snap": l.motion["snap", default: 0], "resize": l.motion["resize", default: 0],
                       "pop": l.motion["pop", default: 0], "vanish": l.motion["vanish", default: 0],
                       "ghostSnap": l.motion["ghostSnap", default: 0], "overlap": l.motion["overlap", default: 0],
                       "gap": l.motion["gap", default: 0],
                       "maxPt": l.motionMax.mapValues(round1), "examples": l.motionExamples],
            "droppedFrames": stats?.droppedFrames ?? 0,
            "stepMsPerS": l.stepMs.mapValues { round2($0 / wall) }, "stepMaxMs": l.stepMaxMs.mapValues(round2),
            "countsPerS": l.counts.mapValues { round2(Double($0) / wall) },
            "writes": l.writes, "rigMsPerS": round2(l.rigMs / wall), "applies": l.applies, "appliesPerS": round1(Double(l.applies) / wall),
            "applyMs": ["n": apply.n, "p50": round2(apply.p50), "p99": round2(apply.p99), "max": round2(apply.max)],
            "memoryMB": ["start": round1(l.memoryStart), "max": round1(l.memoryMax), "end": round1(l.memoryEnd)],
            "diskReadKB": Int(Double(l.usageEnd.diskRead &- l.usageStart.diskRead) / 1024),
            "diskWriteKB": Int(Double(l.usageEnd.diskWrite &- l.usageStart.diskWrite) / 1024),
            "cpuPercent": round1(cpu / wall * 100),
        ]
    }

    private static func stats(_ intervals: [Double], expected: Double) -> FrameIntervalStats? {
        intervals.isEmpty ? nil : FrameIntervalStats(label: "volatility", intervals: intervals, expected: expected)
    }

    static func percentiles(_ values: [Double]) -> (n: Int, p50: Double, p99: Double, max: Double) {
        guard !values.isEmpty else { return (0, 0, 0, 0) }
        let sorted = values.sorted()
        func at(_ q: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * q).rounded()))] }
        return (sorted.count, at(0.5), at(0.99), sorted[sorted.count - 1])
    }
}

/// Over this, a frame moved the reader (the list's acceptance bar, `ListReaderWatch.shiftBar`).
private let shiftBar = 0.5
private func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }
private func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }

/// The replayed Mac, off the main thread: each tick's events and lists are made here, so the
/// main thread pays only what a real publish costs it (the store write and the list's work).
private actor VolatilityFeed {
    private var replay: WorkspacesVolatility

    init(profile: WorkspacesVolatility.Profile, count: Int, seed: UInt64) {
        replay = WorkspacesVolatility(profile: profile, count: count, seed: seed)
    }

    func first() -> [Workspace] { replay.workspaces() }
    func next() -> WorkspacesVolatility.Tick { replay.tick() }
}

/// The app's resource use from the kernel (`proc_pid_rusage`, RUSAGE_INFO_V4, found at run time:
/// libproc's header is not in the iOS SDK): disk bytes read and written, CPU time; and the
/// footprint Xcode's memory gauge shows.
private struct Usage {
    var diskRead: UInt64 = 0
    var diskWrite: UInt64 = 0
    var cpuNs: UInt64 = 0

    private typealias RusageFunction = @convention(c) (Int32, Int32, UnsafeMutableRawPointer) -> Int32
    nonisolated(unsafe) private static let rusage: RusageFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "proc_pid_rusage") else { return nil }
        return unsafeBitCast(symbol, to: RusageFunction.self)
    }()
    private static let timebase: (numer: UInt64, denom: UInt64) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (UInt64(info.numer), UInt64(max(info.denom, 1)))
    }()

    static func now() -> Usage {
        guard let rusage else { return Usage() }
        var buffer = [UInt64](repeating: 0, count: 64)
        let result = buffer.withUnsafeMutableBytes { rusage(getpid(), 4, $0.baseAddress!) }
        guard result == 0 else { return Usage() }
        // rusage_info_v4: a 16-byte uuid (two words here), then user time [2], system time [3], ...,
        // ri_diskio_bytesread [18], ri_diskio_byteswritten [19]; times in mach absolute units.
        let cpu = (buffer[2] &+ buffer[3]) &* timebase.numer / timebase.denom
        return Usage(diskRead: buffer[18], diskWrite: buffer[19], cpuNs: cpu)
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}
#endif
