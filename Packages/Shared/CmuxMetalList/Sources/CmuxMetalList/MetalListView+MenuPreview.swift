// The row under its context menu preview: hidden while the system shows the preview, as a UICollectionView hides
// the cell its menu lifts.
#if os(iOS)
import UIKit

/// A context menu preview's view that says when the system shows it (puts it in a window) and when it is done with it
/// (takes it out). The highlight preview and the dismissal preview are each one; a cancelled press takes it out too.
final class ListMenuPreviewView: UIImageView {
    var onShown: ((Bool) -> Void)?
    private var shown = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard (window != nil) != shown else { return }
        shown = window != nil
        onShown?(shown)
    }
}

extension MetalListView {
    /// A preview of `id` shown or done with: the row draws at opacity 0 while any is shown (`previewedRows`).
    func menuPreview(of id: String, shown: Bool) {
        let count = max(0, (menuPreviewsShown[id] ?? 0) + (shown ? 1 : -1))
        menuPreviewsShown[id] = count == 0 ? nil : count
        let rows = Set(menuPreviewsShown.keys)
        guard engine.previewedRows != rows else { return }
        engine.previewedRows = rows
        setNeedsRedraw()
    }
}
#endif
