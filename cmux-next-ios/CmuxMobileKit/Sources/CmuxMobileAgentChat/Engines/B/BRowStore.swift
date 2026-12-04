#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Synchronization
import UIKit

/// A native row's drawing as it last landed: its layout and its pixels, both made off the main
/// thread. It can be for an older revision of the row while a newer one is on its way: the row
/// keeps showing this one, at this height, until the new layout and pixels land together.
struct BDrawing {
    /// The environment generation it was laid out in (`BRowStore.generation`).
    var generation: Int
    var revision: Int
    var expanded: Bool
    /// nil: the row has no native layout (inline math); it is drawn by SwiftUI.
    var layout: ChatNativeLayout?
    var raster: BRaster?
    /// What the raster was drawn for.
    var request: BRasterRequest?
}

/// One row's work off the main thread: lay it out (unless `layout` is given), and draw it (`draws`).
struct BJob: Sendable {
    var id: String
    var generation: Int
    var revision: Int
    var expanded: Bool
    var kind: ChatRow.Kind
    var environment: ChatNativeEnvironment
    var request: BRasterRequest
    var layout: ChatNativeLayout?
    var draws: Bool

    func run(_ flag: BFlag?) -> BJobResult? {
        if flag?.isCancelled == true { return nil }
        let layout = self.layout ?? ChatNativeLayout.make(kind, id: id, expanded: expanded, environment: environment)
        var raster: BRaster?
        if draws, let layout, case .drawn(let drawn) = layout.content {
            raster = BRasterizer.render(drawn, height: layout.height, request: request, flag: flag)
            if raster == nil { return nil }
        }
        return BJobResult(job: self, layout: layout, raster: raster)
    }
}

struct BJobResult: Sendable {
    var job: BJob
    var layout: ChatNativeLayout?
    var raster: BRaster?
}

/// Results of a batch laid out and drawn on every core at once (`BRowStore.drawNow`).
final class BResults: Sendable {
    private let values: Mutex<[BJobResult?]>
    init(count: Int) { values = Mutex(Array(repeating: nil, count: count)) }
    func set(_ index: Int, _ result: BJobResult?) { values.withLock { $0[index] = result } }
    var all: [BJobResult] { values.withLock { $0.compactMap(\.self) } }
}

/// Engine B's rows and their drawings: the transcript's rows by id with their revisions, which of them
/// are drawn natively, and the work queue that lays them out and draws them off the main thread.
///
/// The queue runs at most `lanes` jobs at once and always starts the pending job nearest the screen
/// (`distance`), so a fling's next rows are drawn before rows it left behind. Each row has at most one
/// job in flight; a newer revision waits for it and then runs. Results land on the main queue and are
/// handed to the list in one batch per turn (`landed`), so a row's new height and its new pixels reach
/// the screen in the same Core Animation transaction.
@MainActor
final class BRowStore {
    var rows: [String: ChatRow] = [:]
    var revisions = ChatRowRevisions()
    var context: ChatRowContext
    private(set) var environment: ChatNativeEnvironment?
    /// Bumped when the environment changes: drawings of an older generation are placeholders.
    private(set) var generation = 0
    /// The light or dark style, scale and width every raster is drawn for.
    private(set) var baseRequest: BRasterRequest?
    private var drawings: [String: BDrawing] = [:]
    /// Bumped each time a row's drawing changes (a node bound to an older one binds again).
    private(set) var commits: [String: Int] = [:]
    /// Pending jobs by row; `urgent` ones (rows on or next to the screen) go first.
    private var pending: [String: BJob] = [:]
    private var urgent: Set<String> = []
    private var running: [String: (revision: Int, draws: Bool, flag: BFlag)] = [:]
    private var landedIDs: [String] = []
    private var landingScheduled = false
    /// Concurrent jobs: enough to keep ahead of a fling without taking every core from the main thread.
    static let lanes = 3
    /// How far a row is from the screen (scheduling order and raster eviction); set by the list.
    var distance: (String) -> CGFloat = { _ in 0 }
    /// Pixels of rows farther than this from the screen are dropped first when over budget.
    var keepDistance: CGFloat = 1500
    /// Rows whose drawings landed this turn.
    var landed: ([String]) -> Void = { _ in }
    /// Measured SwiftUI rows: their height per revision, disclosures and width.
    private var hosted: [String: (revision: Int, fold: Int, width: CGFloat, height: CGFloat)] = [:]
    /// Raster bytes kept before the farthest rows' pixels are dropped (the list sets it to a few
    /// screens' worth for the device: `BTranscriptList.environmentChanged`).
    var rasterBudget = 64 * 1024 * 1024
    private var rasterBytes = 0
    /// Rows that hold pixels now (eviction walks these, not every row laid out).
    private var rastered: Set<String> = []

    // Counters (the bench note and the frame log).
    /// Layouts made on the main thread (a row needed now with nothing laid out).
    private(set) var syncLayouts = 0
    /// Rows drawn on the spot because they reached the screen with no pixels (on every core, the main
    /// thread waiting): the cost of never showing a blank row.
    private(set) var spotDraws = 0
    private(set) var asyncLayouts = 0
    private(set) var asyncDraws = 0
    private(set) var primed = 0
    /// Main-thread time spent laying out and drawing (`makeNow`, `drawNow`), and rasters dropped for the budget.
    private(set) var mainDrawMs: Double = 0
    private(set) var evictions = 0

    init(context: ChatRowContext) {
        self.context = context
    }

    /// A new store: nothing kept.
    func reset(context: ChatRowContext) {
        self.context = context
        rows = [:]
        revisions.removeAll()
        drawings = [:]
        commits = [:]
        hosted = [:]
        rasterBytes = 0
        rastered = []
        cancelAll()
    }

    func setEnvironment(_ environment: ChatNativeEnvironment) {
        guard environment != self.environment else { return }
        self.environment = environment
        generation &+= 1
        cancelAll()
    }

    /// A new look (light or dark, scale, width): every row's pixels are of the old one and go; layouts stay.
    func setBaseRequest(_ request: BRasterRequest) {
        guard request != baseRequest else { return }
        baseRequest = request
        cancelAll()
        for id in rastered {
            drawings[id]?.raster = nil
            drawings[id]?.request = nil
            commits[id, default: 0] &+= 1
        }
        rastered = []
        rasterBytes = 0
    }

    private func cancelAll() {
        for (_, job) in running { job.flag.cancel() }
        running = [:]
        pending = [:]
        urgent = []
    }

    // MARK: Rows

    func expanded(_ id: String) -> Bool {
        guard let row = rows[id] else { return false }
        switch row.kind {
        case .edit(let call, _): return context.surface.disclosures.isOpen("diff-\(call.id)") ?? false
        default: return context.surface.disclosures.isOpen("code-\(id)") ?? false
        }
    }

    /// The states of the disclosures the row draws (as `ChatRowLookup.fold`).
    func fold(_ row: ChatRow) -> Int {
        let disclosures = context.surface.disclosures
        var hasher = Hasher()
        switch row.kind {
        case .tool(let call):
            hasher.combine(disclosures.isOpen("tool-\(call.id)"))
        case .toolGroup(let calls, _):
            hasher.combine(disclosures.isOpen("group-\(calls.first?.id ?? "")"))
            for call in calls { hasher.combine(disclosures.isOpen("tool-\(call.id)")) }
        case .thought:
            hasher.combine(disclosures.isOpen("thought-\(row.id)"))
        case .chiefContext:
            hasher.combine(disclosures.isOpen("chiefContext-\(row.id)"))
        case .whoElse(let id, _):
            hasher.combine(disclosures.isOpen(WhoElseCard.disclosureKey(id)))
        case .edit(let call, _):
            hasher.combine(disclosures.isOpen("diff-\(call.id)"))
            hasher.combine(disclosures.isOpen("tool-\(call.id)"))
        default:
            hasher.combine(disclosures.isOpen("code-\(row.id)"))
        }
        return hasher.finalize()
    }

    /// Drawn natively: a native kind at rest at a standard text size (`ChatNativeEligibility`).
    func eligible(_ row: ChatRow) -> Bool {
        guard let environment else { return false }
        let disclosures = context.surface.disclosures
        return ChatNativeEligibility.drawsNatively(row, accessibilitySize: environment.category.isAccessibilityCategory,
                                                   wrapCode: environment.wrapCode,
                                                   isOpen: { disclosures.isOpen($0) }, isSettling: { disclosures.isSettling($0) })
    }

    func eligible(_ id: String) -> Bool { rows[id].map(eligible) ?? false }

    /// What the row's raster is drawn for: the base look, and an edited-files card's viewed files.
    func request(for id: String) -> BRasterRequest? {
        guard var request = baseRequest else { return nil }
        if case .editedFiles(let changes)? = rows[id]?.kind { request.viewed = ChatNativeRowActions.viewed(changes) }
        return request
    }

    // MARK: Drawings

    /// The row's last landed drawing, whatever its revision.
    func drawing(_ id: String) -> BDrawing? { drawings[id] }

    /// The drawing is of the row as it is now (revision, expanded state, environment).
    func isCurrent(_ id: String) -> Bool {
        guard let drawing = drawings[id] else { return false }
        return drawing.generation == generation && drawing.revision == (revisions[id] ?? 0) && drawing.expanded == expanded(id)
    }

    /// Current, and drawn for the current look (a drawn row) or with no pixels to draw (code, table, math).
    func isComplete(_ id: String) -> Bool {
        guard isCurrent(id), let drawing = drawings[id] else { return false }
        guard let layout = drawing.layout, case .drawn = layout.content else { return true }
        return drawing.raster != nil && drawing.request == request(for: id)
    }

    /// The height the row takes now: its last landed native layout's (of this environment), else its
    /// last measured SwiftUI height, else the estimate. A row waiting for its next layout keeps its
    /// last one's height, so what shows meanwhile is the size it was drawn at.
    func height(of row: ChatRow, width: CGFloat) -> CGFloat {
        let drawing = drawings[row.id]
        if eligible(row), let drawing, drawing.generation == generation, let layout = drawing.layout { return layout.height }
        if let measured = hosted[row.id] { return measured.height }
        // A native row turning SwiftUI (a disclosure the person tapped) starts at its native height.
        if let layout = drawing?.layout { return layout.height }
        return row.estimatedHeight(width: width)
    }

    /// Drawn natively now. A native kind whose layout came out nil (inline math) is SwiftUI. A row
    /// with nothing laid out in this environment is laid out here (it is about to show).
    func isNative(_ id: String) -> Bool {
        guard eligible(id) else { return false }
        if let drawing = drawings[id], drawing.generation == generation { return drawing.layout != nil }
        return makeNow(id, draws: false)?.layout != nil
    }

    /// Lays out (and draws) the row on the main thread, when it must show now and nothing of it landed.
    @discardableResult
    func makeNow(_ id: String, draws: Bool = true) -> BDrawing? {
        guard let row = rows[id], eligible(row), let environment, let request = request(for: id) else { return drawings[id] }
        let started = CACurrentMediaTime()
        defer { mainDrawMs += (CACurrentMediaTime() - started) * 1000 }
        let revision = revisions[id] ?? 0
        let open = expanded(id)
        var layout: ChatNativeLayout?
        if isCurrent(id) {
            layout = drawings[id]?.layout
        } else {
            syncLayouts += 1
            layout = ChatNativeLayout.make(row.kind, id: id, expanded: open, environment: environment)
        }
        var raster: BRaster?
        if let layout, case .drawn(let drawn) = layout.content {
            if isCurrent(id), let shown = drawings[id], shown.raster != nil, shown.request == request {
                raster = shown.raster
            } else if draws {
                spotDraws += 1
                raster = BRasterizer.render(drawn, height: layout.height, request: request)
            }
        }
        commit(BDrawing(generation: generation, revision: revision, expanded: open, layout: layout,
                        raster: raster, request: raster == nil ? nil : request), id: id)
        return drawings[id]
    }

    private func commit(_ drawing: BDrawing, id: String) {
        rasterBytes -= drawings[id]?.raster?.bytes ?? 0
        drawings[id] = drawing
        commits[id, default: 0] &+= 1
        rasterBytes += drawing.raster?.bytes ?? 0
        if drawing.raster != nil { rastered.insert(id) } else { rastered.remove(id) }
        if let queued = pending[id], job(for: id, draws: queued.draws) == nil {
            pending[id] = nil
            urgent.remove(id)
        }
        if rasterBytes > rasterBudget { evictRasters() }
    }

    /// The farthest rows' pixels go first, down to three quarters of the budget; their layouts stay.
    private func evictRasters() {
        let candidates = rastered.map { ($0, distance($0)) }
            .filter { $0.1 > keepDistance }
            .sorted { $0.1 > $1.1 }
        for (id, _) in candidates {
            guard rasterBytes > rasterBudget * 3 / 4 else { break }
            dropRaster(id)
        }
    }

    /// A memory warning: every row's pixels go but those on or next to the screen.
    func relieveMemoryPressure() {
        for id in rastered where distance(id) > 400 { dropRaster(id) }
    }

    private func dropRaster(_ id: String) {
        guard let raster = drawings[id]?.raster else { return }
        rasterBytes -= raster.bytes
        drawings[id]?.raster = nil
        drawings[id]?.request = nil
        commits[id, default: 0] &+= 1
        rastered.remove(id)
        evictions += 1
    }

    func retain(_ ids: Set<String>) {
        rows = rows.filter { ids.contains($0.key) }
        revisions.retain(ids)
        for (id, drawing) in drawings where !ids.contains(id) { rasterBytes -= drawing.raster?.bytes ?? 0 }
        drawings = drawings.filter { ids.contains($0.key) }
        rastered.formIntersection(ids)
        commits = commits.filter { ids.contains($0.key) }
        hosted = hosted.filter { ids.contains($0.key) }
        pending = pending.filter { ids.contains($0.key) }
        urgent.formIntersection(ids)
    }

    // MARK: SwiftUI rows

    /// Records a SwiftUI row's measured height.
    func setHostedHeight(_ height: CGFloat, for id: String, width: CGFloat) {
        guard let row = rows[id] else { return }
        hosted[id] = (revisions[id] ?? 0, fold(row), width, height)
    }

    func hostedHeight(_ id: String) -> CGFloat? { hosted[id]?.height }

    /// The row was measured for what it shows now.
    func hostedIsCurrent(_ id: String, width: CGFloat) -> Bool {
        guard let row = rows[id], let measured = hosted[id] else { return false }
        return measured.revision == (revisions[id] ?? 0) && measured.fold == fold(row) && abs(measured.width - width) < 0.5
    }

    // MARK: Off the main thread

    /// The work the row still needs: a layout, and pixels when `draws`. nil: nothing to do.
    private func job(for id: String, draws: Bool) -> BJob? {
        guard let row = rows[id], eligible(row), let environment, let request = request(for: id) else { return nil }
        if draws ? isComplete(id) : isCurrent(id) { return nil }
        let layout = isCurrent(id) ? drawings[id]?.layout : nil
        return BJob(id: id, generation: generation, revision: revisions[id] ?? 0, expanded: expanded(id), kind: row.kind,
                    environment: environment, request: request, layout: layout, draws: draws)
    }

    /// Queues the rows among `ids` that need work: a layout, and pixels when `draws`.
    func prepare(_ ids: some Sequence<String>, urgent isUrgent: Bool, draws: Bool = true) {
        var added = false
        for id in ids {
            guard let job = job(for: id, draws: draws) else { continue }
            if let queued = pending[id], queued.revision == job.revision, queued.generation == job.generation,
               queued.expanded == job.expanded, queued.request == job.request, queued.draws || !job.draws {
                if isUrgent { urgent.insert(id) }
                continue
            }
            if let flight = running[id], flight.revision == job.revision, flight.draws || !job.draws { continue }
            pending[id] = job
            if isUrgent { urgent.insert(id) }
            added = true
        }
        if added { pump() }
    }

    private func pump() {
        while running.count < Self.lanes, !pending.isEmpty {
            // Nearest first, urgent before the rest; a row with a job in flight waits for it.
            var best: (id: String, score: CGFloat)?
            for id in pending.keys where running[id] == nil {
                let score = distance(id) - (urgent.contains(id) ? 1_000_000 : 0)
                if best.map({ score < $0.score }) ?? true { best = (id, score) }
            }
            guard let id = best?.id, let job = pending.removeValue(forKey: id) else { return }
            let isUrgent = urgent.remove(id) != nil
            let flag = BFlag()
            running[id] = (job.revision, job.draws, flag)
            DispatchQueue.global(qos: isUrgent ? .userInitiated : .utility).async { [weak self] in
                let result = job.run(flag)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.finished(job, result, flag: flag) }
                }
            }
        }
    }

    private func finished(_ job: BJob, _ result: BJobResult?, flag: BFlag) {
        if running[job.id]?.flag === flag { running[job.id] = nil }
        defer { pump() }
        guard let result, !flag.isCancelled, job.generation == generation, rows[job.id] != nil else { return }
        // Older than what shows (another job of a newer revision landed first).
        if let shown = drawings[job.id], shown.generation == generation, shown.revision > job.revision { return }
        // A layout-only job never takes away pixels of the same revision.
        if !job.draws, let shown = drawings[job.id], shown.generation == generation, shown.revision == job.revision { return }
        if job.layout == nil { asyncLayouts += 1 }
        if result.raster != nil { asyncDraws += 1 }
        commit(BDrawing(generation: job.generation, revision: job.revision, expanded: job.expanded, layout: result.layout,
                        raster: result.raster, request: result.raster == nil ? nil : job.request), id: job.id)
        landedIDs.append(job.id)
        guard !landingScheduled else { return }
        landingScheduled = true
        // Every result that lands in this turn of the main queue is handed over together.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.landingScheduled = false
                let ids = self.landedIDs
                self.landedIDs = []
                if !ids.isEmpty { self.landed(ids) }
            }
        }
    }

    /// Lays out and draws `ids` now on every core, the main thread joining in: the rows the chat opens
    /// on (`spot` false), or rows that reached the screen with no pixels (`spot` true).
    func drawNow(_ ids: [String], spot: Bool) {
        let jobs = ids.compactMap { job(for: $0, draws: true) }
        guard !jobs.isEmpty else { return }
        let started = CACurrentMediaTime()
        defer { mainDrawMs += (CACurrentMediaTime() - started) * 1000 }
        for result in Self.runAll(jobs) {
            if spot { spotDraws += 1 } else { primed += 1 }
            if spot, result.job.layout == nil { syncLayouts += 1 }
            // A job running for the same row is of no use now.
            running[result.job.id]?.flag.cancel()
            running[result.job.id] = nil
            commit(BDrawing(generation: result.job.generation, revision: result.job.revision, expanded: result.job.expanded,
                            layout: result.layout, raster: result.raster, request: result.raster == nil ? nil : result.job.request),
                   id: result.job.id)
        }
    }

    nonisolated private static func runAll(_ jobs: [BJob]) -> [BJobResult] {
        guard jobs.count > 1 else { return jobs.compactMap { $0.run(nil) } }
        let results = BResults(count: jobs.count)
        DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
            results.set(index, jobs[index].run(nil))
        }
        return results.all
    }

    var pendingCount: Int { pending.count + running.count }
    var rasterMegabytes: Double { Double(rasterBytes) / 1_048_576 }
}
#endif
