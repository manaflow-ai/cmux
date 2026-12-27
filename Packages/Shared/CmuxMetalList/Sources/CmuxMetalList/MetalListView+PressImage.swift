// The hold's press reaches the screen in the commit it is drawn in: the row's pressed image stands over it until the
// list's frame with the press is presented.
#if os(iOS)
import CmuxMetalListCore
import QuartzCore
import UIKit

/// A UICollectionView's cell highlights in a Core Animation commit, and the render server shows it at the next refresh.
/// The list's press frame is presented with its commit too, but the render server shows a drawable only once the GPU
/// has drawn it, a refresh later when that runs past the refresh's deadline: the Metal gray showed 50 to 75 ms after the
/// press was due where the UIKit row's showed 50 to 60 ms after its touch reached it (the press candidate at
/// b8237c40). The row's pressed image, drawn on the GPU while the finger was still (`prepareHoldImages`), stands over
/// the row in the press's commit, and goes once the frame with the press is presented (`ListPresentLog`: the drawable's
/// present on a device, its GPU end in the simulator), at the next tick: the same pixels either way.
extension MetalListView {
    /// A still finger on row at `point` (in the scroll view): its images, plain and pressed, start drawing now, in one
    /// pass on the GPU, as the hold's would at the menu's ask.
    public func prepareHoldImages(at point: CGPoint) {
        guard let row = engine.row(at: convert(point, from: scrollView)) else { return }
        startHoldImages(row.id)
    }

    /// The press of row `id` was drawn in this turn as frame `serial`: its pressed image, if drawn, stands over the row
    /// in this commit until that frame is presented. Under the scroll view, so the host's live views stay over it.
    public func standInPressImage(_ id: String, frame serial: Int) {
        guard pressImageLayer == nil, surface.presents.newestPresented < serial,
              let display = engine.display(id, with: .pressed), let image = cachedRowImage(id, display.key),
              let row = engine.lastFrame.rows.first(where: { $0.id == id && $0.index != nil }) else { return }
        let imageLayer = CALayer()
        imageLayer.contents = image
        imageLayer.contentsScale = surface.scale
        imageLayer.frame = pixelRect(row.frame)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.insertSublayer(imageLayer, below: scrollView.layer)
        CATransaction.commit()
        pressImageLayer = imageLayer
        pressImageSerial = serial
        startLink()
    }

    /// At each tick: the stand-in goes once the frame with the press is presented.
    func pressImageMayGo() {
        guard let imageLayer = pressImageLayer, surface.presents.newestPresented >= pressImageSerial else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.removeFromSuperlayer()
        CATransaction.commit()
        pressImageLayer = nil
    }
}
#endif
