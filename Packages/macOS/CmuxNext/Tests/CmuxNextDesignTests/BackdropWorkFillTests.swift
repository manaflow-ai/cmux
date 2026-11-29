import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextTestSupport
import Foundation
import Testing

/// A side-framed work (a tall painting at full height on the right of its 16:10 image, over a
/// blurred, darkened copy of itself) filled only the right half of the window, the left half a
/// grey blur (Leo's NIGHTLY read-back, van Gogh's Sunflowers). Unplaced, the art layer now shows
/// the painting alone (the catalog's `work`), aspect-filled over the whole window.
struct BackdropWorkFillMathTests {
    /// A work half the image wide, on the right of a 1600x1000 image.
    static let work = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
    static let image = CGSize(width: 1600, height: 1000)

    @Test func theLayerShowsTheWorkFlippedForABottomLeftLayer() {
        #expect(BackdropWorkFill.layerContentsRect(work: Self.work) == Self.work)
        let top = CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.5)
        #expect(BackdropWorkFill.layerContentsRect(work: top) == CGRect(x: 0.2, y: 0.4, width: 0.6, height: 0.5))
        #expect(BackdropWorkFill.layerContentsRect(work: BackdropWorkFill.whole) == BackdropWorkFill.whole)
    }

    /// A wide view shows a band across the work; a tall one, the work's middle; neither shows
    /// anything outside it.
    @Test func everyViewShapeSeesOnlyTheWork() {
        for view in [CGSize(width: 1600, height: 1000), CGSize(width: 2400, height: 800), CGSize(width: 600, height: 1200)] {
            let shown = BackdropWorkFill.shown(work: Self.work, image: Self.image, view: view)
            #expect(shown.minX >= Self.work.minX - 1e-9 && shown.maxX <= Self.work.maxX + 1e-9, "\(view): \(shown)")
            #expect(shown.minY >= -1e-9 && shown.maxY <= 1 + 1e-9, "\(view): \(shown)")
            // It touches two opposite edges of the work: aspect fill.
            #expect(abs(shown.width - Self.work.width) < 1e-9 || abs(shown.height - Self.work.height) < 1e-9)
            #expect(abs(shown.midX - Self.work.midX) < 1e-9 && abs(shown.midY - Self.work.midY) < 1e-9)
        }
    }

    /// The glass lens's image rect: the work covers the view, the rest of the image runs past it.
    @Test func theDrawnImagePutsTheWorkOverTheView() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let drawn = try #require(BackdropWorkFill.drawnFrame(work: Self.work, image: Self.image, in: bounds))
        let workFrame = CGRect(x: drawn.minX + Self.work.minX * drawn.width, y: drawn.minY,
                               width: Self.work.width * drawn.width, height: drawn.height)
        #expect(workFrame.insetBy(dx: -1e-6, dy: -1e-6).contains(bounds))
        #expect(abs(workFrame.width - bounds.width) < 1e-6)
        #expect(drawn.minX < bounds.minX)
        #expect(BackdropWorkFill.drawnFrame(work: Self.work, image: Self.image, in: .zero) == nil)
    }

    /// The catalog records the painting of a side-framed work and nothing for one that fills it.
    @Test func theCatalogRecordsSideFramedWorks() {
        let sunflowers = BackdropArt.vanGoghSunflowers.workRect
        #expect(sunflowers.minX == 0.55 && abs(sunflowers.maxX - 1) < 1e-9 && sunflowers.minY == 0 && sunflowers.height == 1)
        #expect(BackdropArt.vanGoghStarryNight.workRect == BackdropWorkFill.whole)
        let side = BackdropArt.allCases.filter { $0.workRect != BackdropWorkFill.whole }
        #expect(side.count == 94)
        for art in side { #expect(art.workRect.minX > 0.3 && abs(art.workRect.maxX - 1) < 1e-9 && art.workRect.height == 1, "\(art)") }
    }
}

@MainActor @Suite(.serialized, .closesItsWindows) struct BackdropWorkFillDrawTests {
    /// A bundled side-framed work (The Scream: the full image ships in the app).
    static let art = BackdropArt.munchScream

    @Test(arguments: [CGSize(width: 1000, height: 600), CGSize(width: 1600, height: 500), CGSize(width: 500, height: 900)])
    func aSideFramedWorkFillsTheWindowWithThePaintingAlone(size: CGSize) async throws {
        _ = NSApplication.shared
        #expect(DesignSettings.shared.backgroundPlacements.isEmpty, "a test left a placement set")
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        window.contentView = root
        let backdrop = WindowMaterialView(frame: root.bounds, images: BackdropImageStore(maxPixelSize: 1600),
                                          videos: BackdropVideoPlayers(), fillsWindow: true)
        backdrop.autoresizingMask = [.width, .height]
        root.addSubview(backdrop)
        window.orderFrontRegardless()
        backdrop.apply(WindowBackdrop(ThemeTokens.derive(from: .ghosttyDefault), selection: .art(Self.art)), tint: .black)
        await backdrop.artLoad?.value
        let work = Self.art.workRect
        #expect(work.minX > 0.4 && abs(work.maxX - 1) < 1e-9)

        // The art layer covers the whole window and shows only the painting, aspect-filled.
        #expect(backdrop.artImage != nil)
        #expect(backdrop.artView.frame == backdrop.bounds)
        #expect(backdrop.artView.layer?.contentsGravity == .resizeAspectFill)
        #expect(backdrop.artView.layer?.contentsRect == BackdropWorkFill.layerContentsRect(work: work))
        // The glass lens samples the whole image where the layer draws it: the painting over the window.
        let image = try #require(backdrop.placementImageSize)
        let drawn = try #require(BackdropWorkFill.drawnFrame(work: work, image: image, in: backdrop.bounds))
        #expect(backdrop.glassImageFrame == backdrop.convert(drawn, to: nil))

        // A resize keeps both.
        root.setFrameSize(CGSize(width: size.height, height: size.width))
        backdrop.layoutSubtreeIfNeeded()
        #expect(backdrop.artView.frame == backdrop.bounds)
        #expect(backdrop.artView.layer?.contentsRect == BackdropWorkFill.layerContentsRect(work: work))

        // A placement the person set shows the whole image, placed; without it the painting comes back.
        backdrop.previewPlacement = BackdropPlacement(mode: .fit)
        let fit = try #require(BackdropPlacement(mode: .fit).layerFrame(image: image, in: backdrop.bounds))
        #expect(backdrop.artView.layer?.contentsRect == fit.contentsRect)
        backdrop.previewPlacement = nil
        #expect(backdrop.artView.frame == backdrop.bounds)
        #expect(backdrop.artView.layer?.contentsRect == BackdropWorkFill.layerContentsRect(work: work))

        // A work that fills its image shows all of it.
        backdrop.apply(WindowBackdrop(ThemeTokens.derive(from: .ghosttyDefault), selection: .art(.vanGoghStarryNight)), tint: .black)
        await backdrop.artLoad?.value
        #expect(backdrop.artView.layer?.contentsRect == BackdropWorkFill.whole)
        #expect(backdrop.glassImageFrame == nil)
    }
}
