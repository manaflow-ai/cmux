// The Metal Workspaces list's first rows: the owner's first page on the first frame, the whole list right after.
#if os(iOS)
import CmuxMobileDesign
import Foundation

extension WorkspacesMetalController {
    /// Whether `model`, a model of some pages, shows as it is: the list's first rows, from its first page. The
    /// renderer holds every page (a lift never waits for one, a fling never reaches an end that has not come), but
    /// converting and estimating 5000 rows made the first frame wait for them (5000 rows: first frame at 470 ms
    /// against the UICollectionView list's 324, iPhone 17 Pro simulator, 2026-12-22), where that list mounts its
    /// first page alone. So the first frame draws the page and
    /// the whole list follows it (`scheduleWholeList`). DEBUG `CMUX_METAL_LIST_WHOLE_AT_OPEN=1` holds the whole list
    /// from the first frame (the bench's comparison).
    func showsFirstPageAlone(_ model: WorkspacesListModel) -> Bool {
        guard shownSections.isEmpty, !model.sections.isEmpty, (model.pageWindow?.lowerBound ?? 0) == 0 else { return false }
        #if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_METAL_LIST_WHOLE_AT_OPEN"] == "1" { return false }
        #endif
        return true
    }

    /// After the first frame with the first page: on the next turn of the run loop, the whole list.
    func scheduleWholeList() {
        wholeAfterFirstFrame = false
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.showWholeList() }
        }
    }

    /// The model waiting (or the one shown), traded for the whole list's as any model of some pages is; nothing when
    /// a model since already brought the whole list.
    private func showWholeList() {
        guard let model = pending ?? lastModel, model.hasMore || (model.pageWindow?.lowerBound ?? 0) > 0,
              let actions, let metal else { return }
        timed("ws.metal.wholeList") {
            update(model: model, actions: actions, metal: metal, animated: false, membershipKey: membershipKey ?? 0)
        }
    }
}
#endif
