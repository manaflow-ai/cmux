// DEBUG and Demo builds only: the in-app performance monitor (Settings > Developer > Performance).
#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileLive
import CmuxMobileModel
import UIKit

/// Samples the app once a second while it is used: CPU, memory, the frames the main thread drew,
/// its stalls, and the Workspaces list's own work and layout shifts (`PerfSample`). The dashboard
/// (`PerfServer`) and the stress bench (`WorkspacesStressBench`) read what it keeps: the last
/// hour of samples and the last thousand events.
///
/// It only reads: the list's counters are the ones the rigs already use (`ListApplyProbe`), the
/// shift measure is the stress suite's (`ListReaderWatch`), and nothing it does changes what a
/// list shows or when. Its own cost is one display-link callback a frame and one sample a second.
@MainActor
final class PerfMonitor: NSObject {
    static let sampleLimit = 3600
    static let eventLimit = 1000
    /// Events kept from one second (a flood of stalls says so once it is past this many).
    static let eventsPerSecond = 12

    private(set) var isRunning = false
    private(set) var samples: [PerfSample] = []
    private(set) var events: [PerfEvent] = []
    private(set) var seq = 0
    private(set) var eventSeq = 0
    /// Each sample as it is taken (the bench's own numbers, Settings' status line).
    var onSample: ((PerfSample) -> Void)?
    /// The stress bench in progress: its id, the last second's store writes and write-to-apply
    /// p95, and the Mac's events that wait for the phone to read them.
    var bench: (() -> (id: String, writes: Int, p95: Double, backlog: Int)?)?

    private weak var store: AppStore?
    private var reader = PerfReader()
    private var frames = PerfFrames()
    private var link: CADisplayLink?
    private var timer: Timer?
    private var watch: ListReaderWatchProbe?
    private var lastSampled: TimeInterval?
    private var stalls = 0
    private var stallMs: Double = 0
    private var shifts = 0
    private var maxShift: Double = 0
    private var walls = 0
    private var pageChanges = 0
    private var applies = 0
    private var applyMs: Double = 0
    private var applyMaxMs: Double = 0
    private var shownFrames = 0
    private var movingFrames = 0
    private var eventsThisSecond = 0
    private var lastMemMB: Double?
    private var lastDisk = WorkspaceRowDiskStats()
    private var lastCache = LiveSnapshotStore.DiskStats()
    private var lastContents = WorkspacePayloads.Stats()
    private var observers: [NSObjectProtocol] = []

    init(store: AppStore) {
        self.store = store
        super.init()
    }

    /// The list's frame pace and shift counts since the last `resetWatch()` (a bench run's own).
    var watchSummary: (reader: String, pace: String)? {
        watch.map { ($0.watch.summary, $0.pace.summary) }
    }

    func resetWatch() {
        watch?.reset()
        causes = [:]
        roots = [:]
    }

    /// What held the main thread since the monitor started or the last `resetWatch()` (a bench
    /// run's own), the most time first. Every hold the sampler caught is in it, a single late
    /// frame's too, its time shared among the causes its stacks named (`PerfStallSampler.parts`);
    /// the events keep only the holds of `stackEventBar` and over.
    var topCauses: [PerfCause] { topCauses(Self.causesShown) }

    /// The first `limit` of them (a bench script asks for every cause kept, to add a run's holds up).
    func topCauses(_ limit: Int) -> [PerfCause] {
        causes.values.sorted { ($0.totalMs, $0.cause) > ($1.totalMs, $1.cause) }.prefix(max(0, limit)).map { cause in
            var cause = cause
            cause.totalMs = Self.round1(cause.totalMs)
            cause.cpuMs = Self.round1(cause.cpuMs)
            cause.maxMs = Self.round1(cause.maxMs)
            return cause
        }
    }

    /// The same holds by what began the work (`PerfStallSampler.root`), the most time first.
    func topRoots(_ limit: Int) -> [PerfCause] {
        roots.values.sorted { ($0.totalMs, $0.cause) > ($1.totalMs, $1.cause) }.prefix(max(0, limit)).map { root in
            var root = root
            root.totalMs = Self.round1(root.totalMs)
            root.cpuMs = Self.round1(root.cpuMs)
            root.maxMs = Self.round1(root.maxMs)
            return root
        }
    }

    private var causes: [String: PerfCause] = [:]
    private var roots: [String: PerfCause] = [:]
    /// Causes kept apart; past these, a new one adds to "other causes".
    static let causeLimit = 200
    static let causesShown = 15
    /// A hold this long is an event with its stack, beside the stall event of the same frame.
    static let stackEventBar: Double = 25

    private func noteHold(_ hold: PerfStallSampler.Hold) {
        for part in hold.parts {
            let key = causes[part.cause] != nil || causes.count < Self.causeLimit ? part.cause : "other causes"
            var entry = causes[key] ?? PerfCause(cause: key)
            entry.count += 1
            entry.totalMs += part.ms
            // The thread's own running time, shared as the hold's time is.
            entry.cpuMs += hold.ms > 0 ? hold.cpuMs * part.ms / hold.ms : 0
            if part.ms > entry.maxMs {
                entry.maxMs = part.ms
                entry.stack = part.stack
            }
            causes[key] = entry
        }
        for part in hold.roots {
            let key = roots[part.cause] != nil || roots.count < Self.causeLimit ? part.cause : "other roots"
            var entry = roots[key] ?? PerfCause(cause: key)
            entry.count += 1
            entry.totalMs += part.ms
            entry.cpuMs += hold.ms > 0 ? hold.cpuMs * part.ms / hold.ms : 0
            entry.maxMs = max(entry.maxMs, part.ms)
            roots[key] = entry
        }
        // The stack of the cause that took most of it.
        if hold.ms >= Self.stackEventBar, let most = hold.parts.first { event("stack", value: hold.ms, detail: most.stack) }
    }

    /// The auto-scroller moves the list from code: those frames are not the reader's to measure.
    var codeScrolls: Bool {
        get { watch?.codeScrolls ?? false }
        set { watch?.codeScrolls = newValue }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        reader = PerfReader()
        _ = reader.cpu()
        lastSampled = ProcessInfo.processInfo.systemUptime
        ListApplyProbe.shared.tallying = true
        _ = ListApplyProbe.shared.takeCounts()

        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link

        // The Workspaces list's reader and frame pace, whenever it is on screen.
        let watch = ListReaderWatchProbe(name: "workspaces") { ListApplyProbe.shared.listView["workspaces"]?() as? UIScrollView }
        watch.showsLabel = false
        watch.onStall = { [weak self] ms, state, parts in self?.noteStall(ms, state: state, parts: parts) }
        watch.onShift = { [weak self] shift, detail in self?.noteShift(shift, detail: detail) }
        watch.start()
        self.watch = watch
        // The probe times each apply for its own pace; the monitor counts them all, moving or not.
        let inner = ListApplyProbe.shared.onApplyTime
        ListApplyProbe.shared.onApplyTime = { [weak self] list, ms in
            inner?(list, ms)
            guard list == "workspaces", let self else { return }
            applies += 1
            applyMs += ms
            applyMaxMs = max(applyMaxMs, ms)
        }

        // The list's pages: each time it shows more workspaces, or its first page again.
        ListApplyProbe.shared.onPage = { [weak self] list, places, more in
            guard list == "workspaces", let self else { return }
            let before = listPlaces
            listPlaces = places
            guard before != places else { return }
            if before != nil { pageChanges += 1 }
            let rows = store?.workspaces.count ?? 0
            let how = before.map { places.upperBound > $0.upperBound ? "next page" : places.lowerBound < $0.lowerBound ? "page before" : "page given up" } ?? "first"
            event("page", value: Double(places.count), detail: "\(how): the list holds workspaces \(places.lowerBound + 1) to \(places.upperBound) of \(rows)"
                + (more ? "" : " (through the last)"))
        }

        // A change of pages that moved the rows on screen: a layout shift, with the list's state.
        ListApplyProbe.shared.onPageShift = { [weak self] list, points, detail in
            guard list == "workspaces", let self else { return }
            noteShift(points.isFinite ? abs(points) : 99_999, detail: "page " + detail)
        }

        // The scroll reached the end of the rows the list held: the next page was late.
        ListApplyProbe.shared.onPageWall = { [weak self] list, detail in
            guard list == "workspaces", let self else { return }
            walls += 1
            event("wall", detail: "the scroll reached the " + detail.replacingOccurrences(of: "|", with: " of the rows held before the page beyond came: "))
        }

        ListApplyProbe.shared.onTopJump = { [weak self] list, animated in
            guard list == "workspaces" else { return }
            self?.event("top", detail: animated ? "status bar tap from another page: the first page came back and the list scrolled to its top"
                : "status bar tap from another page: the first page came back at its top, with no scroll (Reduce Motion, or a list shorter than its screen)")
        }

        // The scroll indicator dragged to rows the list did not hold: how long they took to show.
        ListApplyProbe.shared.onSeek = { [weak self] list, ms in
            guard list == "workspaces" else { return }
            self?.event("seek", value: ms.rounded(), detail: "the scroll indicator went outside the pages held: the rows there showed \(Int(ms.rounded())) ms later")
        }

        // Where a bench's scroll left the list's scroll indicator, and the list's place then.
        ListApplyProbe.shared.onIndicator = { [weak self] list, detail in
            guard list == "workspaces" else { return }
            self?.event("knob", detail: detail)
        }

        // What the main thread was running each time it was held (`PerfStallSampler`).
        PerfStallSampler.shared.start { [weak self] hold in self?.noteHold(hold) }

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.event("memory", value: PerfReader.footprintMB(), detail: "memory warning")
                }
            },
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.frames.pause() }
            },
        ]
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        link?.invalidate()
        link = nil
        timer?.invalidate()
        timer = nil
        PerfStallSampler.shared.stop()
        ListApplyProbe.shared.onPage = nil
        ListApplyProbe.shared.onPageShift = nil
        ListApplyProbe.shared.onPageWall = nil
        ListApplyProbe.shared.onTopJump = nil
        ListApplyProbe.shared.onSeek = nil
        ListApplyProbe.shared.onIndicator = nil
        lastMemMB = nil
        watch?.stop()
        watch = nil
        ListApplyProbe.shared.tallying = false
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    @objc private func frame(_ link: CADisplayLink) {
        frames.frame(timestamp: link.timestamp, expected: link.targetTimestamp - link.timestamp)
        guard let list = ListApplyProbe.shared.listView["workspaces"]?() as? UIScrollView, list.window != nil else { return }
        shownFrames += 1
        if list.isDragging || list.isDecelerating { movingFrames += 1 }
    }

    private func noteStall(_ ms: Double, state: String, parts: String) {
        stalls += 1
        stallMs += ms
        let place = switch state {
        case "d": "finger down"
        case "c": "coasting"
        case "r": "at rest"
        default: "list off screen"
        }
        event("stall", value: ms, detail: "\(place) [\(parts)]")
    }

    /// The places of the workspaces the list's pages show (`ListApplyProbe.onPage`; nil before the first).
    private var listPlaces: Range<Int>?

    private func noteShift(_ shift: CGFloat, detail: String) {
        shifts += 1
        maxShift = max(maxShift, Double(shift))
        // "how|row id|how it was drawn": a row's id leaves the app only when it is one of the
        // bench's own fake rows (SECURITY.md, "The performance dashboard").
        var parts = detail.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        if parts.count == 3, !parts[1].contains(PerfTools.benchMacID) { parts[1] = "row" }
        event("shift", value: Double(shift), detail: parts.joined(separator: "|"))
    }

    /// Keeps an event (a bench marks its start and end through this too).
    func event(_ kind: String, value: Double = 0, detail: String) {
        eventsThisSecond += 1
        guard eventsThisSecond <= Self.eventsPerSecond || kind == "bench" else { return }
        eventSeq += 1
        let said = eventsThisSecond == Self.eventsPerSecond ? detail + " (more this second not kept)" : detail
        events.append(PerfEvent(seq: eventSeq, t: Date().timeIntervalSince1970, kind: kind, value: (value * 10).rounded() / 10, detail: said))
        if events.count > Self.eventLimit { events.removeFirst(events.count - Self.eventLimit) }
    }

    private func sample() {
        let now = ProcessInfo.processInfo.systemUptime
        let wall = max(0.001, now - (lastSampled ?? now - 1))
        lastSampled = now
        // A gap of many seconds: the app was in the background. Start again from here.
        guard wall < 5 else {
            _ = reader.cpu(now: now)
            _ = frames.take()
            lastMemMB = nil
            resetSecond()
            return
        }
        let cpu = reader.cpu(now: now)
        let drawn = frames.take()
        let counts = ListApplyProbe.shared.takeCounts()
        seq += 1
        var sample = PerfSample()
        sample.seq = seq
        sample.t = Date().timeIntervalSince1970
        sample.cpu = Self.round1(cpu.process)
        sample.cpuMain = Self.round1(cpu.main)
        sample.memMB = Self.round1(PerfReader.footprintMB())
        sample.availMB = Self.round1(PerfReader.availableMB())
        sample.heapMB = Self.round1(PerfReader.heapMB())
        // A jump in one second is an event of its own: the stacks beside it say what was running.
        if let before = lastMemMB, sample.memMB - before >= Self.memoryJumpMB {
            event("memory", value: sample.memMB, detail: "+\(Int((sample.memMB - before).rounded())) MB in one second")
        }
        lastMemMB = sample.memMB
        sample.fps = Self.round1(Double(drawn.frames) / wall)
        sample.hitchMs = Self.round1(drawn.hitchMs / wall)
        sample.worstFrameMs = Self.round1(drawn.worstMs)
        sample.lateFrames = drawn.late
        sample.stalls = stalls
        sample.stallMs = Self.round1(stallMs)
        sample.thermal = PerfReader.thermal()
        sample.rows = store?.workspaces.count ?? 0
        if let list = ListApplyProbe.shared.listView["workspaces"]?() as? UICollectionView {
            sample.listRows = (0..<list.numberOfSections).reduce(0) { $0 + list.numberOfItems(inSection: $1) }
            sample.listViews = list.subviews.count
            let bounds = list.bounds
            for view in list.subviews {
                guard let cell = view as? UICollectionViewCell else {
                    sample.listOther += 1
                    continue
                }
                guard cell.isHidden || !cell.frame.intersects(bounds) else { continue }
                // A cell the list still answers for draws a row; one kept for reuse draws none.
                if list.indexPath(for: cell) != nil { sample.listOff += 1 } else { sample.listHidden += 1 }
            }
            if list.window != nil, list.bounds.height > 0 {
                sample.listScreens = Self.round1(Double((list.contentOffset.y + list.adjustedContentInset.top) / list.bounds.height))
            }
        }
        let disk = WorkspaceRowDisk.current
        sample.rawRows = disk.memoryRows
        sample.diskRows = disk.diskRows
        sample.diskMB = Self.round2(Double(disk.diskBytes) / 1_048_576)
        sample.diskReads = max(0, disk.reads - lastDisk.reads)
        sample.diskWrites = max(0, disk.writes - lastDisk.writes)
        sample.diskReadMs = Self.round2(Double(disk.readNanos &- lastDisk.readNanos) / 1_000_000)
        sample.diskWriteMs = Self.round2(Double(disk.writeNanos &- lastDisk.writeNanos) / 1_000_000)
        sample.diskSlowestReadMs = Self.round2(Double(WorkspaceRowDisk.takeSlowestRead()) / 1_000_000)
        lastDisk = disk
        let cache = LiveSnapshotStore.standard.disk
        sample.cacheSaves = max(0, cache.saves - lastCache.saves)
        sample.cacheSaveMs = Self.round1(Double(cache.nanos &- lastCache.nanos) / 1_000_000)
        sample.cacheWrittenKB = Self.round1(Double(max(0, cache.writtenBytes - lastCache.writtenBytes)) / 1024)
        sample.cacheMB = Self.round2(Double(cache.bytesOnDisk) / 1_048_576)
        sample.cacheRows = max(0, cache.rowsWritten - lastCache.rowsWritten)
        sample.cacheMoved = max(0, cache.rowsMoved - lastCache.rowsMoved)
        let contents = WorkspacePayloads.shared.stats
        sample.contentRows = contents.memoryRows
        sample.contentDiskRows = contents.diskRows
        sample.contentMB = Self.round2(Double(contents.diskBytes) / 1_048_576)
        sample.contentReads = max(0, contents.reads - lastContents.reads)
        sample.contentPrepared = max(0, contents.prepared - lastContents.prepared)
        sample.contentWrites = max(0, contents.writes - lastContents.writes)
        sample.contentReadMs = Self.round2(Double(contents.readNanos &- lastContents.readNanos) / 1_000_000)
        sample.contentSlowestReadMs = Self.round2(Double(WorkspacePayloads.shared.takeSlowestRead()) / 1_000_000)
        lastContents = contents
        lastCache = cache
        if let places = ListApplyProbe.shared.pageWindow["workspaces"] ?? nil {
            sample.listFrom = places.lowerBound
            sample.listLimit = places.count
        }
        sample.applies = applies
        sample.applyMs = Self.round1(applyMs)
        sample.applyMaxMs = Self.round1(applyMaxMs)
        sample.cells = counts["ws.cell.configure"] ?? 0
        sample.measures = counts["ws.cell.measure"] ?? 0
        sample.inboxWhole = counts["ws.inbox.whole"] ?? 0
        sample.inboxPatch = counts["ws.inbox.patch"] ?? 0
        sample.modelWhole = counts["ws.model.whole"] ?? 0
        sample.modelPatch = counts["ws.model.patch"] ?? 0
        sample.rowBodies = counts["ws.row.body"] ?? 0
        sample.holds = counts["ws.fastHold"] ?? 0
        sample.shifts = shifts
        sample.maxShift = Self.round1(maxShift)
        sample.walls = walls
        sample.pages = pageChanges
        sample.listShown = shownFrames > 0
        sample.moving = shownFrames > 0 ? Self.round1(Double(movingFrames) / Double(shownFrames)) : 0
        if let bench = bench?() {
            sample.bench = bench.id
            sample.writes = bench.writes
            sample.writeToApplyP95 = bench.p95
            sample.backlog = bench.backlog
        }
        samples.append(sample)
        if samples.count > Self.sampleLimit { samples.removeFirst(samples.count - Self.sampleLimit) }
        resetSecond()
        onSample?(sample)
    }

    private func resetSecond() {
        stalls = 0
        stallMs = 0
        shifts = 0
        maxShift = 0
        walls = 0
        pageChanges = 0
        applies = 0
        applyMs = 0
        applyMaxMs = 0
        shownFrames = 0
        movingFrames = 0
        eventsThisSecond = 0
    }

    /// A rise in the app's memory within one second that is kept as an event.
    static let memoryJumpMB: Double = 40

    private static func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }
    private static func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    /// The samples and events after the given numbers, as the dashboard reads them.
    func since(sample: Int, event: Int) -> (samples: [PerfSample], events: [PerfEvent]) {
        (samples.filter { $0.seq > sample }, events.filter { $0.seq > event })
    }
}
#endif
