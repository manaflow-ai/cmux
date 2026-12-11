#if os(iOS) && DEBUG
import CmuxMobileModel
import SwiftUI
import UIKit

/// `-cmux-mobile-demo workspaces-empty-groups`: the Workspaces list with the mock Mac Studio's
/// groups (Ship open, Docs folded) and two groups no workspace is in ("Later" open, "Archive"
/// folded). Each empty group folds and opens as the others do (Aziz, 2026-12-04: "i should be able to
/// open / close empty groups as well"), then Ship folds and opens to show a group with rows is unchanged.
extension DemoDriver {
    static let emptyGroupsDemoMac = "mac-studio"

    func workspacesEmptyGroups() async {
        let store = shell.store
        let mac = Self.emptyGroupsDemoMac
        // The groups the Mac lists first: the list reads them when the rows below arrive.
        shell.mockCreation.listedGroups = AppStore.mockListedGroups
        if !store.workspaces.contains(where: { $0.group != nil }) { store.workspaces = AppStore.mockGroups(store.workspaces) }
        shell.tab = .workspaces
        await pause(2.4)
        let steps: [(id: String, pause: Double)] = [
            (AppStore.mockLaterGroup.id, 1.8), (AppStore.mockLaterGroup.id, 1.8),
            (AppStore.mockArchiveGroup.id, 1.8), (AppStore.mockArchiveGroup.id, 1.8),
            (AppStore.mockShipGroup.id, 1.8), (AppStore.mockShipGroup.id, 2.4),
        ]
        for step in steps {
            toggleGroupFold(step.id, on: mac)
            await pause(step.pause)
        }
    }

    /// Folds or opens one group of `macID` as a tap on its header does, empty or not.
    private func toggleGroupFold(_ groupID: String, on macID: String) {
        let creator = shell.creator
        guard let group = creator.foldableGroups(on: macID).first(where: { $0.id == groupID }) else { return }
        // As the header's tap: with Reduce Motion on, the fold lands at once.
        let fold: Animation? = UIAccessibility.isReduceMotionEnabled ? nil : .smooth
        withAnimation(fold) { creator.setGroupCollapsed(group, on: macID, !group.isCollapsed) }
    }
}
#endif
