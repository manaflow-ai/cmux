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
    /// (the parity run at 9a515e4d), where the UICollectionView's slot dims at once.
    func rowImage(_ id: String) -> CGImage? {
        guard let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }) else { return nil }
        if let cached = rowImageCache, cached.id == id, cached.display === row.display { return cached.image }
        guard let image = surface.renderRow(id) else { return nil }
        rowImageCache = (id, row.display, image)
        return image
    }

    /// After a frame: each preview the system shows draws its row as the list has it now. A UICollectionView's menu
    /// lifts and flies back the cell itself, so a row the menu's action changed shows the change in its preview; the
    /// Metal preview was the row's image from the menu's start, and the pin clip at 68255119 showed the row without its
    /// pin for 0.75 s after the dismissal ended, where the UIKit list's showed it as the dismissal ended. Drawn again
    /// only when the row's display changed or its parts are moving (a badge fading in), while a preview shows.
    func refreshMenuPreviews() {
        guard !menuPreviewsShown.isEmpty else { return }
        for view in menuPreviewViews.allObjects where view.window != nil {
            guard let row = engine.lastFrame.rows.first(where: { $0.id == view.rowID && $0.index != nil }) else { continue }
            let moving = !row.overrides.isEmpty || !row.fadingOut.isEmpty
            guard row.display !== view.display || moving || view.partsMoving else { continue }
            view.partsMoving = moving
            guard let image = surface.renderRow(view.rowID) else { continue }
            view.image = UIImage(cgImage: image, scale: surface.scale, orientation: .up)
            view.display = row.display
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
        ListRenderTracing.event("menu-will-display")
        guard let id = Self.rowID(configuration.identifier), menusShown.insert(id).inserted else { return }
        menuPreview(of: id, shown: true)
        drawWithCommit()
    }

    /// The menu goes: its row stays clear until the dismissal ends (the dismissal preview, flying back to the slot,
    /// keeps it clear while it shows).
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                       willEndFor configuration: UIContextMenuConfiguration,
                                       animator: (any UIContextMenuInteractionAnimating)?) {
        ListRenderTracing.event("menu-will-end")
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
