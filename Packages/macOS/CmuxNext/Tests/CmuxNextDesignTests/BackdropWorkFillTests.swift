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
    struct Case: Decodable {
        let work: [Double]
        let image: [Double]
        let view: [Double]
        let contentsRect: [Double]
        let shown: [Double]
        let drawn: [Double]?
    }

    struct Fixture: Decodable { let cases: [Case] }

    /// The table the Rust spec (`cmux-config` `backdrop_work_fill`) writes.
    static func fixture() throws -> Fixture {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let file = root.appendingPathComponent("cmux-tui/crates/cmux-config/tests/fixtures/backdrop-work-fill-cases.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
    }

    static func rect(_ v: [Double]) -> CGRect { CGRect(x: v[0], y: v[1], width: v[2], height: v[3]) }

    /// The mirror matches every Rust case: the layer's contentsRect, the part a view shows, and
    /// where the whole picture is drawn (Rust's top-left rect, flipped into a bottom-left bounds).
    @Test func theMirrorMatchesEveryRustCase() throws {
        let cases = try Self.fixture().cases
        #expect(cases.count > 10)
        for item in cases {
            let work = Self.rect(item.work)
            let image = CGSize(width: item.image[0], height: item.image[1])
            let view = CGSize(width: item.view[0], height: item.view[1])
            BackdropPlacementMathTests.near(BackdropWorkFill.layerContentsRect(work: work), item.contentsRect, "contentsRect \(item.work)")
            BackdropPlacementMathTests.near(BackdropWorkFill.shown(work: work, image: image, view: view), item.shown, "shown \(item.work) \(item.view)")
            let drawn = BackdropWorkFill.drawnFrame(work: work, image: image, in: CGRect(origin: .zero, size: view))
            #expect((drawn == nil) == (item.drawn == nil), "drawn \(item.work) \(item.image) \(item.view)")
            if let drawn, let want = item.drawn {
                let flipped = CGRect(x: drawn.minX, y: view.height - drawn.maxY, width: drawn.width, height: drawn.height)
                BackdropPlacementMathTests.near(flipped, want, "drawn \(item.work) \(item.view)")
            }
        }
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
