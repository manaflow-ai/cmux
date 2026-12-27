// A held row's images (its menu preview, its drag image), drawn without the main thread waiting for the GPU while the
// finger is down.
#if os(iOS)
import CmuxMetalListCore
import QuartzCore
import UIKit

/// The drag's lift and the menu never wait for these images. The hold's main thread waited for the GPU to draw them
/// (two passes at fed7918e, one behind the press's frame at 0dc09a45 and 0928794d), and on a loaded host (cmux30,
/// load 109) the hold's move came before the drag's lift began: the row neither lifted nor showed its menu, where the
/// UIKit list lifted on the same gesture in the same run. Each image is now committed to the GPU and lands when drawn.
/// Until it lands, a preview shows the row as the screen has it, from the render server (`liveRowView`: no GPU wait on
/// this thread), so the system's lift and scale always move the row, never an empty view:
/// - the highlight preview, its drawn image replacing the stand-in once it lands (the row stays drawn under it);
/// - the drag's lift, which has begun and takes its preview now;
/// - the dismissal preview, after the menu, draws a missing image (no finger is down; `rowImage`).
extension MetalListView {
    /// The menu's interaction asks for row `id`'s menu (a finger held past the touch delay): its images unpressed (the
    /// lift) and pressed (the highlight, the host's press then showing) start drawing, after the press's frame. The
    /// host's press is set by then (`onMenuHold` comes first), so the unpressed display is asked for without it.
    func startHoldImages(_ id: String) {
        guard let plain = engine.display(id, without: .pressed), let pressed = engine.display(id, with: .pressed)
        else { return }
        drawRowImagesLater(id, [plain, pressed])
    }

    /// The hold's press, drawn in the ask's own turn and presented with its commit, ahead of the images on the GPU; with
    /// every drawable in use, at the next tick. Marked for the display link (paused at rest), the press drew a tick or
    /// two later, behind the image pass: the UIKit row's gray showed 16 to 45 ms before the Metal row's in every drag
    /// and menu clip of the parity run at ec2023a6 (163 to 207 ms after the touch, Metal 218 to 242).
    func drawHoldPress() {
        drawWithCommit(waitsForDrawable: false)
    }

    /// The highlight preview's image, if drawn; else it starts drawing (with the lift's, unpressed) and the image if
    /// that pass landed before returning (a drawer that completes at once), else nil. The preview is not yet among
    /// `menuPreviewViews` then, so a pass that lands here must be read back here, or the preview keeps its stand-in.
    func holdPreviewImage(_ id: String, display: ListRowDisplay) -> CGImage? {
        if let image = cachedRowImage(id, display.key) { return image }
        var displays = [display]
        if display.key.state.contains(.pressed), let lift = engine.display(id, without: .pressed) { displays.append(lift) }
        drawRowImagesLater(id, displays)
        return cachedRowImage(id, display.key)
    }

    public func cachedRowImage(_ id: String, _ key: ListLayoutKey) -> CGImage? {
        rowImageCache?.id == id ? rowImageCache?.images[key] : nil
    }

    /// Starts drawing the images of row `id` the cache lacks and nobody draws yet, in one pass, without waiting. A pass
    /// that cannot start (three frames on the GPU) starts when a GPU slot frees: from the completion of the frame that
    /// held it (`ListSurface.whenGPUSlotFrees`), while the row is still the one cached.
    func drawRowImagesLater(_ id: String, _ displays: [ListRowDisplay]) {
        if rowImageCache?.id != id {
            rowImageCache = (id, [:])
            rowImagesDrawing = []
        }
        var missing: [ListRowDisplay] = []
        for display in displays where rowImageCache?.images[display.key] == nil && !rowImagesDrawing.contains(display.key)
            && !missing.contains(where: { $0.key == display.key }) {
            missing.append(display)
        }
        guard !missing.isEmpty else { return }
        for display in missing { rowImagesDrawing.insert(display.key) }
        let done: ([CGImage]?) -> Void = { [weak self] images in self?.rowImagesDrawn(id, missing, images) }
        let begun = rowImageDrawer.map { $0(id, missing, done) } ?? surface.renderRowsLater(id, displays: missing, done: done)
        guard !begun else { return }
        for display in missing { rowImagesDrawing.remove(display.key) }
        guard !rowImagesAwaitSlot else { return }
        rowImagesAwaitSlot = true
        surface.whenGPUSlotFrees { [weak self] in
            guard let self else { return }
            self.rowImagesAwaitSlot = false
            guard self.rowImageCache?.id == id else { return }
            self.drawRowImagesLater(id, displays)
        }
    }

    /// A pass of row `id`'s images landed (nil: the GPU failed it): each goes in the cache and into the previews
    /// waiting for it.
    func rowImagesDrawn(_ id: String, _ displays: [ListRowDisplay], _ images: [CGImage]?) {
        guard rowImageCache?.id == id else { return }
        for display in displays { rowImagesDrawing.remove(display.key) }
        guard let images, images.count == displays.count else { return }
        for (display, image) in zip(displays, images) { rowImageCache?.images[display.key] = image }
        guard let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }) else { return }
        for view in menuPreviewViews.allObjects where view.rowID == id {
            guard let key = view.display?.key, let image = cachedRowImage(id, key), view.image?.cgImage !== image
            else { continue }
            fill(view, image: image, row: row)
        }
        updatePreviewedRows()
    }

    /// `view` shows `image` in place of its stand-in: its fill, and the live parts the drawn row lacks (a spinner) over
    /// it.
    func fill(_ view: ListMenuPreviewView, image: CGImage, row: ListVisibleRow) {
        view.standIn?.removeFromSuperview()
        view.standIn = nil
        view.image = UIImage(cgImage: image, scale: surface.scale, orientation: .up)
        view.backgroundColor = .systemBackground
        guard !view.hasOverlays else { return }
        view.hasOverlays = true
        for overlay in previewOverlays?(row) ?? [] { view.addSubview(overlay) }
    }

    /// `row` as the screen shows it now, cut from a render-server snapshot of the list (`snapshotView`, no GPU wait on
    /// this thread): a preview's stand-in until its drawn image lands. Nil off screen.
    func liveRowView(_ row: ListVisibleRow) -> UIView? {
        let started = CACurrentMediaTime()
        guard window != nil, let snapshot = snapshotView(afterScreenUpdates: false) else { return nil }
        let clip = UIView(frame: CGRect(origin: .zero, size: row.frame.size))
        clip.clipsToBounds = true
        clip.isUserInteractionEnabled = false
        snapshot.frame.origin = CGPoint(x: -row.frame.minX, y: -row.frame.minY)
        clip.addSubview(snapshot)
        surface.onTimed?("preview stand-in", started, (CACurrentMediaTime() - started) * 1000)
        return clip
    }

    /// Whether a preview of row `id` the system shows, or is about to, still waits for its image: the row stays drawn
    /// under it (its stand-in shows the screen, and a snapshot that follows the list stays whole).
    func waitsForImage(_ id: String) -> Bool {
        menuPreviewViews.allObjects.contains { $0.rowID == id && $0.image == nil && !$0.finished }
    }

    /// The rows drawn clear: each with a preview shown (or its menu showing) whose image is drawn.
    func updatePreviewedRows() {
        let rows = Set(menuPreviewsShown.keys.filter { !waitsForImage($0) })
        guard engine.previewedRows != rows else { return }
        engine.previewedRows = rows
        if !drawWithCommit() { setNeedsRedraw() }
    }
}
#endif
