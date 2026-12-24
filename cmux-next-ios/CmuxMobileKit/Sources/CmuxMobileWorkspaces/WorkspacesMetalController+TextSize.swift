#if os(iOS)
@preconcurrency import CmuxMetalList
import SwiftUI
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

    /// A hosted view at the list's text size, as a self-sizing cell's content takes its collection view's. The hosting
    /// controller is no child of a view controller, and its view takes a new size from the views above it only in a
    /// layout after the list's: measured as the list's size changed, it read the old one (a Mac line 18 pt high at
    /// Large and at AX-XL), so the size is the view's own.
    static func sized(_ view: AnyView, _ category: UIContentSizeCategory) -> AnyView {
        guard let size = DynamicTypeSize(category) else { return view }
        return AnyView(view.environment(\.dynamicTypeSize, size))
    }
}
#endif
