// DEBUG and Demo builds only: the list bench's view of the Metal Workspaces list (CMUX_LIST_BENCH_RENDERER=metal,
// CmuxMobileShell's WorkspacesListBench; ~/Development/reports/metal-sidebar/PLAN.md "Bench contract").
#if DEBUG && os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import UIKit

@MainActor
final class WorkspacesMetalBenchSurface: ListBenchSurface {
    private weak var controller: WorkspacesMetalController?
    private var counted = ListEngineCounters()

    private init(_ controller: WorkspacesMetalController) { self.controller = controller }

    /// The bench finds the Metal list mounted last.
    static func register(_ controller: WorkspacesMetalController) {
        let surface = WorkspacesMetalBenchSurface(controller)
        ListBenchSurfaces.register("workspaces", renderer: "metal") { [surface] in surface.controller == nil ? nil : surface }
    }

    var benchScrollView: UIScrollView? { controller?.list?.scrollView }

    func benchVisibleRowIDs() -> [String] {
        guard let list = controller?.list else { return [] }
        return list.engine.lastFrame.rows.filter { $0.index != nil && $0.id.hasPrefix("ws.") }
            .sorted { $0.origin.y < $1.origin.y }.map { String($0.id.dropFirst(3)) }
    }

    /// Rows the frame had no layout for, and any run of 24 pt or more of the viewport no row covers (the old
    /// list's measure, so the two compare).
    func benchSlots() -> ListBenchSlots {
        guard let list = controller?.list else { return ListBenchSlots(slots: 0, blank: 0) }
        let frame = list.engine.lastFrame
        var blank = frame.blankRows
        let top = CGFloat(list.engine.contentInsetTop) - min(0, CGFloat(frame.offset))
        let bottom = min(list.bounds.height - CGFloat(list.engine.contentInsetBottom),
                         CGFloat(frame.contentHeight - frame.offset - list.engine.contentInsetBottom))
        var uncovered = 0.0
        if bottom > top {
            var y = top
            for rect in frame.rows.filter({ $0.index != nil && $0.opacity > 0.01 }).map(\.frame).sorted(by: { $0.minY < $1.minY }) {
                if rect.minY - y >= 24 {
                    uncovered += rect.minY - y
                    blank += 1
                }
                y = max(y, rect.maxY)
                if y >= bottom { break }
            }
            if bottom - y >= 24 {
                uncovered += bottom - y
                blank += 1
            }
        }
        return ListBenchSlots(slots: frame.rows.count, blank: blank, uncoveredPt: uncovered)
    }

    func benchTakeCounters() -> [String: Double] {
        guard let list = controller?.list else { return [:] }
        let now = list.engine.counters
        defer { counted = now }
        return [
            "n.rowsLaidOut": Double(now.rowsLaidOut - counted.rowsLaidOut),
            "n.syncLayouts": Double(now.syncLayouts - counted.syncLayouts),
            "n.backgroundLayouts": Double(now.backgroundLayouts - counted.backgroundLayouts),
            "n.blankFrames": Double(now.blankFrames - counted.blankFrames),
            "n.frames": Double(now.frames - counted.frames),
            "applies": Double(now.snapshotsApplied - counted.snapshotsApplied),
        ]
    }
}
#endif
