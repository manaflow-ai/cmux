import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextWakeups

/// The Updated card's kept picture (``SidebarUpdatedCardPicture``): drawn beneath
/// its page in the card's first frame, while the page loads, then cleared when the page reports its words. The
/// page's view is drawn (alpha 1, still clear) from that first frame, so the hand-off adds, shows or moves no view
/// and the pixels stay those of the settled card when its look is the one kept.
extension SidebarUpdatedCardHost {
    /// The picture's key for the card as it rests now; nil while it is not at rest at a known size.
    var pictureKey: SidebarUpdatedCardPicture.Key? {
        guard let card, island != nil, !previewIsOpen, heldOffset == nil, !standsOffRest, closingFrame == nil else { return nil }
        let size = cardRect.size
        guard size.width > 0, size.height > 0 else { return nil }
        return SidebarUpdatedCardPicture.Key(card: card, size: size, scale: DesignSettings.shared.uiScale,
                                             appearance: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]))
    }

    /// Draws the kept picture of this card's look before its page has reported, once per showing.
    func showPictureIfKept() {
        if showsPicture { placePicture() }
        guard !pictureTried, !drawn, let key = pictureKey else { return }
        pictureTried = true
        guard let picture = pictures.load(key) else { return }
        pictureNeedsSurface = picture.needsSurface
        pictureLayer.contents = picture.image
        pictureLayer.contentsScale = window?.backingScaleFactor ?? 2
        showsPicture = true
        placePicture()
        Motion.withoutAnimation { island?.view.alphaValue = 1 }
    }

    /// The picture over the card's own rect, in the layer's geometry.
    private func placePicture() {
        var rect = cardRect
        if isFlipped, pictureView.layer?.isGeometryFlipped != true { rect.origin.y = bounds.height - rect.maxY }
        pictureLayer.frame = rect
    }

    func clearPicture() {
        guard showsPicture else { return }
        pictureLayer.contents = nil
        showsPicture = false
    }

    /// Keeps the settled card's picture for the next launch, a beat after its last report (so a burst of reports
    /// takes one picture), when its look is not the one kept already.
    func keepPictureSoon() {
        pictureKeep?.cancel()
        pictureKeepDeadline.schedule(after: .seconds(1), reason: "updated card picture") { @MainActor [weak self] in
            // task-owner: this view (cancelled by the next report or the card's going); one picture per settle.
            // main-hop-allow: an async page capture (its await suspends off the main thread) that no frame or scheduler queue can await; bounded to one per settled card look per run and cancelled by the next report
            self?.pictureKeep = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, drawn, let key = pictureKey, key != keptPictureKey,
                      let island, island.view.bounds.size == cardRect.size else { return }
                let needsSurface = island.nativeCardSurface
                guard let image = await island.picture(), !Task.isCancelled, key == pictureKey,
                      self.island === island, island.nativeCardSurface == needsSurface,
                      Self.keepsClearCorners(image) else { return }
                // The PNG encodes off the main thread (hang-watch 3cbda935f7; PNGEncodeCallSiteTests).
                guard let png = await image.pngDataOffMain(), !Task.isCancelled, key == pictureKey,
                      self.island === island, island.nativeCardSurface == needsSurface else { return }
                keptPictureKey = key
                pictures.save(png: png, for: key, needsSurface: needsSurface)
            }
        }
    }

    /// The picture kept the card's clear corners: a capture that filled them (an engine that drew an opaque
    /// backing) would draw a box behind the glass, so it is not kept.
    static func keepsClearCorners(_ image: CGImage) -> Bool {
        guard image.width > 0, image.height > 0,
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let corner = image.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)) else { return false }
        context.draw(corner, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        guard let data = context.data else { return false }
        return data.load(fromByteOffset: 3, as: UInt8.self) < 16
    }
}
