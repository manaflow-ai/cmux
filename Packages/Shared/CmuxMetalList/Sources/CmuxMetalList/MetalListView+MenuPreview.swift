// The row under its context menu preview: hidden while the system shows the preview, as a UICollectionView hides
// the cell its menu lifts.
#if os(iOS)
import CmuxMetalListCore
import UIKit

/// A context menu preview's view that says when the system shows it (puts it in a window) and when it is done with it
/// (takes it out). The highlight preview and the dismissal preview are each one; a cancelled press takes it out too.
final class ListMenuPreviewView: UIImageView {
    var onShown: ((Bool) -> Void)?
    private var shown = false
    /// The row it shows, the display its image was drawn from, and whether that row's parts were mid-motion then
    /// (`refreshMenuPreviews`).
    var rowID = ""
    var display: ListRowDisplay?
    var partsMoving = false
    /// The live parts the drawn row lacks are over its image (`MetalListView.fill`).
    var hasOverlays = false
    /// The row as the screen showed it, standing in until the drawn image lands (`MetalListView.liveRowView`).
    var standIn: UIView?
    /// Where the system flies it, in the list's coordinates (`MetalListView.menuDismissalLanded`).
    var targetCenter: CGPoint?
    /// The system showed it and has taken it away: it waits for no image (`MetalListView.waitsForImage`).
    private(set) var finished = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard (window != nil) != shown else { return }
        shown = window != nil
        if !shown { finished = true }
        onShown?(shown)
    }
}

extension MetalListView {
    /// Row `id` drawn alone, as an image, from the display it has now: the drag's lift (`rowPreview`) and the menu's
    /// dismissal preview take the image the hold drew (`+HoldImages`), or draw it now, waiting for the GPU. The lift has
    /// begun by then (the system waits for its preview) and the dismissal comes after the menu: no finger waits on it.
    /// Drawn again at every lift, a render and a read back on the main thread, the slot stood empty for 35 ms after the
    /// card began to move and the drag stalled 70 ms (the parity run at 9a515e4d), where the UICollectionView's slot dims
    /// at once. Kept by layout key, so the held row's pressed and unpressed images are both at hand.
    func rowImage(_ id: String) -> CGImage? {
        guard let display = previewDisplay(id) else { return nil }
        return rowImage(id, display: display)
    }

    func rowImage(_ id: String, display: ListRowDisplay) -> CGImage? {
        if let image = cachedRowImage(id, display.key) { return image }
        if rowImageCache?.id != id {
            rowImageCache = (id, [:])
            rowImagesDrawing = []
        }
        guard let image = surface.renderRows(id, displays: [display], why: "rows waited")?.first else { return nil }
        rowImageCache?.images[display.key] = image
        return image
    }

    /// The display a preview of `id` draws: the row's now, a state set since the last frame included (a press let go
    /// as the lift begins, a turn before the drag takes the image).
    func previewDisplay(_ id: String) -> ListRowDisplay? {
        guard engine.lastFrame.rows.contains(where: { $0.id == id && $0.index != nil }) else { return nil }
        return engine.display(id)
    }

    /// After a frame: each preview the system shows draws its row as the list has it now. A UICollectionView's menu
    /// lifts and flies back the cell itself, so a row the menu's action changed shows the change in its preview; the
    /// Metal preview was the row's image from the menu's start, and the pin clip at 68255119 showed the row without its
    /// pin for 0.75 s after the dismissal ended, where the UIKit list's showed it as the dismissal ended. Drawn again
    /// only when the row's display changed or its parts are moving (a badge fading in), while a preview shows.
    ///
    /// The menu's lifted preview and its dismissal preview are both in the window as the dismissal starts: one image a
    /// row each frame serves both (the pin clips to 0cccd639 drew the row twice a frame, 1.5 to 2.7 ms each, for the
    /// 0.58 s of the flight).
    func refreshMenuPreviews() {
        guard !menuPreviewsShown.isEmpty else { return }
        var drawnNow: [String: CGImage] = [:]
        for view in menuPreviewViews.allObjects where view.window != nil {
            guard let row = engine.lastFrame.rows.first(where: { $0.id == view.rowID && $0.index != nil }),
                  let display = previewDisplay(view.rowID) else { continue }
            let moving = !row.overrides.isEmpty || !row.fadingOut.isEmpty
            guard display.key != view.display?.key || moving || view.partsMoving else { continue }
            view.partsMoving = moving
            view.display = display
            // Mid-motion each frame draws anew (the dismissal's flight, after the menu). A still row (a press let go)
            // takes its kept image, or shows it once drawn (`rowImagesDrawn`): the menu's preview while the finger is
            // down never waits for the GPU.
            if moving, let image = drawnNow[view.rowID] ?? surface.renderRow(view.rowID, display: display) {
                drawnNow[view.rowID] = image
                fill(view, image: image, row: row)
            } else if let image = cachedRowImage(view.rowID, display.key) {
                fill(view, image: image, row: row)
            } else {
                drawRowImagesLater(view.rowID, [display])
            }
        }
    }

    /// A preview of `id` shown or done with: the row draws at opacity 0 while any is shown (`previewedRows`), and
    /// shows or clears in the commit that shows or takes away the preview, as the collection view hides and shows the
    /// cell. Drawn on the next tick, the row's slot stood empty for a frame as the menu's last preview went (the pin
    /// clip at 9a515e4d: the slot under the group header empty, the pinned row 7 ms later).
    func menuPreview(of id: String, shown: Bool) {
        let count = max(0, (menuPreviewsShown[id] ?? 0) + (shown ? 1 : -1))
        menuPreviewsShown[id] = count == 0 ? nil : count
        updatePreviewedRows()
    }

    /// The menu starts to show: its row is clear from now, in this commit, as the collection view hides the cell its
    /// menu lifts. The system puts the preview in a window a frame or more into the lift, and until then the row showed
    /// in its slot under the rising preview (3 frames in the parity run's rename clip at 6816e940).
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                       animator: (any UIContextMenuInteractionAnimating)?) {
        onMenuHold?(nil)
        guard let id = Self.rowID(configuration.identifier), menusShown.insert(id).inserted else { return }
        menuPreview(of: id, shown: true)
        drawWithCommit()
    }

    /// The menu goes: its row stays clear until the dismissal ends (the dismissal preview, flying back to the slot,
    /// keeps it clear while it shows).
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       willEndFor configuration: UIContextMenuConfiguration,
                                       animator: (any UIContextMenuInteractionAnimating)?) {
        if Self.rowID(configuration.identifier) == menuAskedRow { menuAskedRow = nil }
        guard let id = Self.rowID(configuration.identifier), menusShown.contains(id) else { return }
        let animated = animator != nil
        let done = { [weak self] in
            guard let self, self.menusShown.remove(id) != nil else { return }
            self.menuPreview(of: id, shown: false)
            self.menuDismissalLanded(id, animated: animated)
        }
        if let animator { animator.addCompletion(done) } else { done() }
    }

    static func rowID(_ identifier: any NSCopying) -> String? {
        identifier as? String ?? (identifier as? NSString).map { $0 as String }
    }
}
#endif
