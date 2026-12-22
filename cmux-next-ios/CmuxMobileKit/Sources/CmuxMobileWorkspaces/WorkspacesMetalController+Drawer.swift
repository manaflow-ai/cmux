#if os(iOS)
import Foundation

extension WorkspacesMetalController {
    /// Whether the list shows no workspace and no group (its empty screen): the search drawer stays open over it,
    /// as over the UICollectionView list's empty screen, and tucks over any list with rows, however short
    /// (`PullDownSearchLists.isEmpty`). A list with rows answers at its first one.
    var showsNoRows: Bool {
        !shownSections.contains { section in
            section.items.contains { id in
                switch items[id] {
                case .row?, .group?: true
                default: false
                }
            }
        }
    }
}
#endif
