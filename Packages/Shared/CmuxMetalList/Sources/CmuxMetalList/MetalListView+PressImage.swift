// The hold's press reaches the screen in a commit of its own, as a cell's highlight does: the row's pressed image
// stands over it until the list's frame with the press replaces it, in that frame's own transaction.
#if os(iOS)
import CmuxMetalListCore
import QuartzCore
import UIKit

/// A UICollectionView's cell highlights in a Core Animation commit, and the render server shows it at the next refresh.
/// The list presents each frame with its transaction (`presentsWithTransaction`), and the render server holds that
/// transaction until the GPU has drawn the drawable: a layer added in the press's own turn waited with it, and the
/// Metal gray showed 17 to 28 ms after the press was due where the UIKit row's showed 8 to 32 ms after its touch
/// reached it (the press candidates at b8237c40 and 3d7f451e). The row's pressed image, drawn on the GPU while the
/// finger was still (`prepareHoldImages`), goes up over the page's backdrop in a commit flushed at once; the press's
/// frame then draws, and the image comes down in that frame's transaction, so the render server swaps one for the
/// other at one refresh. The image is the list's own pressed row over the colour behind the list: the same pixels.
extension MetalListView {
    /// A still finger on row at `point` (in the scroll view): its images, plain and pressed, start drawing now, in one
    /// pass on the GPU, as the hold's would at the menu's ask.
    public func prepareHoldImages(at point: CGPoint) {
        guard let row = engine.row(at: convert(point, from: scrollView)) else { return }
        startHoldImages(row.id)
    }

    /// Row `id` was just pressed: its pressed image, if drawn, goes up over the row now, over `backdrop` (the colour
    /// behind the list), and the commit is flushed. Under the scroll view, so the host's live views stay over it.
    /// True when the image went up; the next frame drawn takes it down (`pressImageMayGo`).
    @discardableResult
    public func standInPressImage(_ id: String, backdrop: UIColor) -> Bool {
        guard pressImageLayer == nil,
              let display = engine.display(id, with: .pressed), let image = cachedRowImage(id, display.key),
              let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }) else { return false }
        let imageLayer = CALayer()
        imageLayer.contents = image
        imageLayer.contentsScale = surface.scale
        imageLayer.backgroundColor = backdrop.resolvedColor(with: traitCollection).cgColor
        imageLayer.frame = pixelRect(row.frame)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.insertSublayer(imageLayer, below: scrollView.layer)
        CATransaction.commit()
        pressImageLayer = imageLayer
        pressImageRowID = id
        // Its own commit, now: not the frame's, which waits for the GPU.
        CATransaction.flush()
        startLink()
        return true
    }

    /// After a frame is drawn: the stand-in comes down in that frame's transaction, which shows the press itself. At a
    /// tick, once its row is no longer pressed (let go before a frame showed the press, whose unpressed frame is the
    /// one shown and is not drawn again).
    func pressImageMayGo() {
        guard let imageLayer = pressImageLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.removeFromSuperlayer()
        CATransaction.commit()
        pressImageLayer = nil
        pressImageRowID = nil
    }
}
#endif
