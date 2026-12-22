#if os(iOS)
@preconcurrency import CmuxMetalList
import UIKit

extension WorkspacesMetalController {
    /// A Dynamic Type change measures the SwiftUI items over the list again (Mac lines, the asleep note,
    /// placeholders), as the UIKit list's self-sizing cells take their new height: they kept the height of the old
    /// size, so the rows under a Mac line sat where the old text size put them.
    func watchTextSize(on list: MetalListView) {
        list.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (_: MetalListView, _: UITraitCollection) in
            self?.textSizeChanged()
        }
    }

    func textSizeChanged() {
        guard let list, list.traitCollection.preferredContentSizeCategory != hostedTextSize else { return }
        updateHosted()
    }
}
#endif
