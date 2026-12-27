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

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard (window != nil) != shown else { return }
        shown = window != nil
        onShown?(shown)
    }
}

extension MetalListView {
    /// Row `id` drawn alone, as an image, from the display it has now. The menu's preview draws it as the menu appears,
    /// and the system drag's lift out of that menu takes the same image: drawn again at the lift, a render and a read
    /// back on the main thread, the slot stood empty for 35 ms after the card began to move and the drag stalled 70 ms
    /// (the parity run at 9a515e4d), where the UICollectionView's slot dims at once. Kept by layout key, so the held
    /// row's pressed and unpressed images are both at hand (`highlightImage`).
    func rowImage(_ id: String) -> CGImage? {
        guard let display = previewDisplay(id) else { return nil }
        return rowImage(id, display: display)
    }

    func rowImage(_ id: String, display: ListRowDisplay) -> CGImage? {
        drawRowImages(id, [display])
        return rowImageCache?.id == id ? rowImageCache?.images[display.key] : nil
    }

    /// Draws the images of row `id` the cache lacks for `displays`, all in one offscreen pass (`renderRows`).
    func drawRowImages(_ id: String, _ displays: [ListRowDisplay]) {
        if rowImageCache?.id != id { rowImageCache = (id, [:]) }
        var missing: [ListRowDisplay] = []
        for display in displays where rowImageCache?.images[display.key] == nil
            && !missing.contains(where: { $0.key == display.key }) {
            missing.append(display)
        }
        guard !missing.isEmpty, let images = surface.renderRows(id, displays: missing) else { return }
        for (display, image) in zip(missing, images) { rowImageCache?.images[display.key] = image }
    }

    /// The display a preview of `id` draws: the row's now, a state set since the last frame included (a press let go
    /// as the lift begins, a turn before the drag takes the image).
    func previewDisplay(_ id: String) -> ListRowDisplay? {
        guard engine.lastFrame.rows.contains(where: { $0.id == id && $0.index != nil }) else { return nil }
        return engine.display(id)
    }

    /// A finger held on row `id` (the menu's interaction asks for its menu): its images unpressed (the drag's lift)
    /// and pressed (the menu's highlight, the host's press then showing) are drawn now, in one pass, before the press's
    /// frame is drawn. Drawn at the highlight instead, the pass waited behind that frame on the GPU: on a loaded host
    /// the hold's main thread was held 284 ms at fed7918e and 0dc09a45, the hold's move came before the drag's lift
    /// began, and the row neither lifted nor showed its menu. Before the press, the hold waited for one pass too.
    func drawHoldImages(_ id: String) {
        guard let plain = engine.display(id), let pressed = engine.display(id, with: .pressed) else { return }
        drawRowImages(id, [plain, pressed])
    }

    /// The menu's highlight preview of `id`: the row as it is now. A held row shows pressed, as the collection view's
    /// cell under the finger; the lift lets the press go and the drag takes the row unpressed. Both images are drawn in
    /// one pass (`drawRowImages`): as the hold began (`drawHoldImages`), or here when it did not.
    func highlightImage(_ id: String) -> CGImage? {
        guard let display = previewDisplay(id) else { return nil }
        var displays = [display]
        if display.key.state.contains(.pressed), let lift = engine.display(id, without: .pressed) { displays.append(lift) }
        drawRowImages(id, displays)
        return rowImageCache?.id == id ? rowImageCache?.images[display.key] : nil
    }

    /// After a frame: each preview the system shows draws its row as the list has it now. A UICollectionView's menu
    /// lifts and flies back the cell itself, so a row the menu's action changed shows the change in its preview; the
    /// Metal preview was the row's image from the menu's start, and the pin clip at 68255119 showed the row without its
    /// pin for 0.75 s after the dismissal ended, where the UIKit list's showed it as the dismissal ended. Drawn again
    /// only when the row's display changed or its parts are moving (a badge fading in), while a preview shows.
    func refreshMenuPreviews() {
        guard !menuPreviewsShown.isEmpty else { return }
        for view in menuPreviewViews.allObjects where view.window != nil {
            guard let row = engine.lastFrame.rows.first(where: { $0.id == view.rowID && $0.index != nil }),
                  let display = previewDisplay(view.rowID) else { continue }
            let moving = !row.overrides.isEmpty || !row.fadingOut.isEmpty
            guard display.key != view.display?.key || moving || view.partsMoving else { continue }
            view.partsMoving = moving
            // Mid-motion each frame draws anew; a still row (a press let go) takes its kept image.
            let drawn = moving ? surface.renderRow(view.rowID, display: display) : rowImage(view.rowID, display: display)
            guard let image = drawn else { continue }
            view.image = UIImage(cgImage: image, scale: surface.scale, orientation: .up)
            view.display = display
        }
    }

    /// A preview of `id` shown or done with: the row draws at opacity 0 while any is shown (`previewedRows`), and
    /// shows or clears in the commit that shows or takes away the preview, as the collection view hides and shows the
    /// cell. Drawn on the next tick, the row's slot stood empty for a frame as the menu's last preview went (the pin
    /// clip at 9a515e4d: the slot under the group header empty, the pinned row 7 ms later).
    func menuPreview(of id: String, shown: Bool) {
        let count = max(0, (menuPreviewsShown[id] ?? 0) + (shown ? 1 : -1))
        menuPreviewsShown[id] = count == 0 ? nil : count
        let rows = Set(menuPreviewsShown.keys)
        guard engine.previewedRows != rows else { return }
        engine.previewedRows = rows
        if !drawWithCommit() { setNeedsRedraw() }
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
        guard let id = Self.rowID(configuration.identifier), menusShown.contains(id) else { return }
        let done = { [weak self] in
            guard let self, self.menusShown.remove(id) != nil else { return }
            self.menuPreview(of: id, shown: false)
        }
        if let animator { animator.addCompletion(done) } else { done() }
    }

    static func rowID(_ identifier: any NSCopying) -> String? {
        identifier as? String ?? (identifier as? NSString).map { $0 as String }
    }
}
#endif
