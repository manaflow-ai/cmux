// DEBUG and Demo builds only: the list bench's view of the Metal Workspaces list (CMUX_LIST_BENCH_RENDERER=metal,
// CmuxMobileShell's WorkspacesListBench). Its counters are the old list's (`OldWorkspacesBenchSurface`: the owner's
// counts and named step timings) plus the Metal list's own: rows laid out, rows patched, heights estimated.
#if DEBUG && os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import UIKit

@MainActor
final class WorkspacesMetalBenchSurface: ListBenchSurface {
    private weak var controller: WorkspacesMetalController?
    private var counted = ListEngineCounters()
    private var converted = 0
    private var probing = false
    private var phaseMs: [String: Double] = [:]
    private var phaseMax: [String: Double] = [:]
    /// Frames whose drawn rows left a 24 pt run uncovered mid-animation (`benchSlots`), since the last take.
    private var animatedGapFrames = 0
    /// The surface's frame serial at the last take: the frames made since, against the frames presented.
    private var madeSerial = 0

    /// Under the bench (`CMUX_LIST_BENCH`) it probes from the list's mount, so the open phase has its step timings
    /// as the old list's surface does.
    private init(_ controller: WorkspacesMetalController) {
        self.controller = controller
        if ProcessInfo.processInfo.environment["CMUX_LIST_BENCH"].map({ !$0.isEmpty }) == true { probe() }
    }

    /// The bench finds the Metal list mounted last.
    static func register(_ controller: WorkspacesMetalController) {
        let surface = WorkspacesMetalBenchSurface(controller)
        ListBenchSurfaces.register("workspaces", renderer: "metal") { [surface] in surface.controller == nil ? nil : surface }
    }

    var benchScrollView: UIScrollView? { controller?.list?.scrollView }

    /// The Metal list's controller, for tests that read its engine and its snapshot builder.
    var mountedController: WorkspacesMetalController? { controller }

    /// Where each row on screen was drawn at the last tick (`benchIsAnimating`).
    private var onScreen: [String: OnScreenRow] = [:]

    /// A row on screen as the last frame drew it: what motion changes.
    struct OnScreenRow: Equatable {
        var frame: CGRect
        var opacity: CGFloat
        var scale: CGFloat
        var clip: CGRect?
        var parts: [Double]
    }

    /// The list animates on screen this tick: the engine has motion (a spinner's turn alone is not an animation of the
    /// list's) and a row on screen was drawn moved, faded, scaled or clipped since the last tick, or came or went. The
    /// old list's measure (`OldWorkspacesBenchSurface`) is a Core Animation animation on a visible cell, so motion the
    /// engine keeps for rows below the screen is not counted: at n500 the bench's insert-remove adds its rows below
    /// Needs You and Pinned, both lists' screens held still (2 changed frames of 330 in each recording at 68255119), and
    /// `engine.hasMotion` read 302 animating ticks for Metal against old's 0, which the animation check refused.
    func benchIsAnimating() -> Bool {
        guard let list = controller?.list else { return false }
        let now = Self.onScreen(list.engine.lastFrame)
        defer { onScreen = now }
        return list.engine.hasMotion && now != onScreen
    }

    /// The rows of `frame` that show on screen (inside the viewport, not transparent), by id.
    static func onScreen(_ frame: ListFrame) -> [String: OnScreenRow] {
        let viewport = CGRect(origin: .zero, size: frame.viewportSize)
        var out: [String: OnScreenRow] = [:]
        for row in frame.rows where row.opacity > 0.01 && row.frame.intersects(viewport) {
            let visible = row.clip.map { $0.intersects(viewport) } ?? true
            guard visible else { continue }
            var parts: [Double] = []
            for tag in row.overrides.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                let o = row.overrides[tag]!
                parts += [Double(tag.rawValue)] + [o.dx, o.dy, o.rotation, o.opacity, o.scale].map(Double.init)
            }
            parts += row.fadingOut.map { Double($0.opacity) }
            out[row.id] = OnScreenRow(frame: row.frame, opacity: row.opacity, scale: row.scale, clip: row.clip, parts: parts)
        }
        return out
    }

    func benchScrollToRow(_ workspaceID: String) -> Bool {
        let id = WorkspacesListModel.rowID(workspaceID)
        guard let controller, controller.list?.engine.index(of: id) != nil else { return false }
        controller.scrollTo(id, atTop: true, animated: false, completion: nil)
        return true
    }

    func benchVisibleRowIDs() -> [String] {
        guard let list = controller?.list else { return [] }
        return list.engine.lastFrame.rows.filter { $0.index != nil && $0.id.hasPrefix("ws.") }
            .sorted { $0.origin.y < $1.origin.y }.map { String($0.id.dropFirst(3)) }
    }

    /// Rows the frame had no layout for, and any run of 24 pt or more of the viewport no row slot covers: the old
    /// list's measure, on what it reads. UIKit's `visibleCells` give each cell's final frame mid-animation (a deleted
    /// cell is gone at once), so the slots here are the target layout's too (`targetSlots`). The drawn frame's gaps
    /// as rows spring to new slots or fade (a row that lost a status line while the rows under it glide up) count
    /// apart, in `n.animatedGapFrames`: the old list's measure has no such number.
    func benchSlots() -> ListBenchSlots {
        guard let list = controller?.list else { return ListBenchSlots(slots: 0, blank: 0) }
        let frame = list.engine.lastFrame
        let drawn = Self.gaps(frame.rows.filter { $0.index != nil && $0.opacity > 0.01 }.map(\.frame), list: list, frame: frame)
        if drawn.points > 0 { animatedGapFrames += 1 }
        let slots = Self.gaps(list.engine.targetSlots(), list: list, frame: frame)
        // A `pending` row drawn is an empty slot (its row was not converted in time): blank, as a slot with no layout.
        let pending = frame.rows.filter { row in
            guard row.index != nil, let content = row.row?.content(as: WorkspacesMetalContent.self) else { return false }
            if case .pending = content.body { return true }
            return false
        }.count
        return ListBenchSlots(slots: frame.rows.count, blank: frame.blankRows + slots.runs + pending, uncoveredPt: slots.points)
    }

    /// The runs of 24 pt or more between the viewport's content top and bottom that no rect covers.
    private static func gaps(_ rects: [CGRect], list: MetalListView, frame: ListFrame) -> (runs: Int, points: Double) {
        let top = CGFloat(list.engine.contentInsetTop) - min(0, CGFloat(frame.offset))
        let bottom = min(list.bounds.height - CGFloat(list.engine.contentInsetBottom),
                         CGFloat(frame.contentHeight - frame.offset - list.engine.contentInsetBottom))
        guard bottom > top else { return (0, 0) }
        var runs = 0, points = 0.0, y = top
        for rect in rects.sorted(by: { $0.minY < $1.minY }) {
            if rect.minY - y >= 24 {
                points += rect.minY - y
                runs += 1
            }
            y = max(y, rect.maxY)
            if y >= bottom { break }
        }
        if bottom - y >= 24 {
            points += bottom - y
            runs += 1
        }
        return (runs, points)
    }

    /// Turns the owner's counts and step timings on, as the old list's surface does.
    private func probe() {
        guard !probing else { return }
        probing = true
        let probe = ListApplyProbe.shared
        probe.tallying = true
        probe.onPhase = { [weak self] name, ms in
            self?.phaseMs[name, default: 0] += ms
            self?.phaseMax[name] = max(self?.phaseMax[name] ?? 0, ms)
        }
    }

    func benchTakeCounters() -> [String: Double] {
        guard let controller, let list = controller.list else { return [:] }
        probe()
        let now = list.engine.counters
        let rowsConverted = controller.snapshots.rowsConverted
        var out: [String: Double] = [:]
        for (name, count) in ListApplyProbe.shared.takeCounts() { out["n." + name] = Double(count) }
        for (name, ms) in phaseMs { out["ms." + name] = (ms * 100).rounded() / 100 }
        for (name, ms) in phaseMax { out["msMax." + name] = (ms * 100).rounded() / 100 }
        out["n.animatedGapFrames"] = Double(animatedGapFrames)
        // What reached the screen since the last take (each take ends one recording and begins the next).
        let presents = list.surface.presents.end()
        out.merge(WorkspacesMetalPresentCounters.counters(presents, framesMade: list.surface.frameSerial - madeSerial)) { _, new in new }
        madeSerial = list.surface.frameSerial
        list.surface.presents.begin()
        phaseMs = [:]
        phaseMax = [:]
        animatedGapFrames = 0
        defer {
            counted = now
            converted = rowsConverted
        }
        return out.merging([
            "n.rowsConverted": Double(rowsConverted - converted),
            "n.rowsUpdated": Double(now.rowsUpdated - counted.rowsUpdated),
            "n.heightsEstimated": Double(now.heightsEstimated - counted.heightsEstimated),
            "n.rowsLaidOut": Double(now.rowsLaidOut - counted.rowsLaidOut),
            "n.syncLayouts": Double(now.syncLayouts - counted.syncLayouts),
            "n.backgroundLayouts": Double(now.backgroundLayouts - counted.backgroundLayouts),
            "n.blankFrames": Double(now.blankFrames - counted.blankFrames),
            "n.frames": Double(now.frames - counted.frames),
            "applies": Double(now.snapshotsApplied - counted.snapshotsApplied),
        ]) { _, metal in metal }.merging(relayouts(now)) { _, metal in metal }
    }

    /// Every row laid out again in the phase, by cause (`ListEngineCounters`).
    private func relayouts(_ now: ListEngineCounters) -> [String: Double] {
        var out: [String: Double] = [:]
        out["n.relayout.width"] = Double(now.widthRelayouts - counted.widthRelayouts)
        out["n.relayout.scale"] = Double(now.scaleRelayouts - counted.scaleRelayouts)
        out["n.relayout.appearance"] = Double(now.appearanceRelayouts - counted.appearanceRelayouts)
        out["n.relayout.late"] = Double(now.relayoutsAfterFirstFrame - counted.relayoutsAfterFirstFrame)
        out["n.landingsOffScreen"] = Double(now.landingsOffScreen - counted.landingsOffScreen)
        return out
    }
}
#endif
