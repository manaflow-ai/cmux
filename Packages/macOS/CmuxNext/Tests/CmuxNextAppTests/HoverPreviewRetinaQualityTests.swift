import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBridge
@testable import CmuxNextBrowser
import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
@testable import CmuxNextTerminal
import CoreGraphics
import Foundation
import Testing

/// Verifies crisp Retina thumbnail pixel density, aspect-preserving cover scaling, fast decoded cache reuse,
/// and upgrade/invalidation behavior across horizontal tab hover previews and vertical sidebar workspace previews.
@MainActor @Suite(.serialized) struct HoverPreviewRetinaQualityTests {
    private static func opaqueImage(width: Int, height: Int) throws -> CGImage {
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo
        ))
        context.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.92, green: 0.94, blue: 0.97, alpha: 1))
        for y in stride(from: 20, to: height - 20, by: 24) {
            context.fill(CGRect(x: 24, y: y, width: max(40, width - 48), height: 4))
        }
        return try #require(context.makeImage())
    }

    private static func transparentImage(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 1.0, alpha: 1))
        context.fill(CGRect(x: 10, y: 10, width: width / 2, height: height / 2))
        return try #require(context.makeImage())
    }

    @Test func coverScalingMatchesRetinaCardAcrossLandscapeAndPortraitSplits() throws {
        let target = CGSize(width: 672, height: 420)

        // 16:10 Retina browser/terminal pane -> exact 1:1 physical pixels.
        let wide16x10 = try #require(PreviewImageCache.coverPixelSize(for: CGSize(width: 2880, height: 1800), targetPixelSize: target))
        #expect(wide16x10 == CGSize(width: 672, height: 420))

        // 16:9 pane -> covers full 420 px card height (zero vertical upscaling under resizeAspectFill).
        let wide16x9 = try #require(PreviewImageCache.coverPixelSize(for: CGSize(width: 1920, height: 1080), targetPixelSize: target))
        #expect(wide16x9.height == 420)
        #expect(wide16x9.width == 747)

        // 4:5 portrait split pane -> covers full 672 px card width instead of shrinking to 176x220.
        let portrait = try #require(PreviewImageCache.coverPixelSize(for: CGSize(width: 1440, height: 1800), targetPixelSize: target))
        #expect(portrait.width == 672)
        #expect(portrait.height == 840)

        // Extreme sliver pane stays memory-bounded.
        let sliver = try #require(PreviewImageCache.coverPixelSize(for: CGSize(width: 300, height: 4000), targetPixelSize: target))
        #expect(max(sliver.width, sliver.height) <= max(target.width, target.height) * 2 + 1)

        // Never upscales a smaller source.
        #expect(PreviewImageCache.coverPixelSize(for: CGSize(width: 320, height: 200), targetPixelSize: target) == nil)
    }

    @Test func coverFittedPreservesOpaqueFastPathAndTransparency() throws {
        let opaque = try Self.opaqueImage(width: 1440, height: 1800)
        let scaledOpaque = PreviewImageCache.coverFitted(opaque, CGSize(width: 672, height: 420))
        #expect(scaledOpaque.width == 672)
        #expect(scaledOpaque.height == 840)
        #expect([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(scaledOpaque.alphaInfo))

        let clear = try Self.transparentImage(width: 1200, height: 800)
        let scaledClear = PreviewImageCache.coverFitted(clear, CGSize(width: 600, height: 400))
        #expect(scaledClear.width == 600)
        #expect(scaledClear.height == 400)
        #expect(!PreviewImageCache.isOpaque(scaledClear))
    }

    @Test func decodedCoverSkipsCopyForRawBitmapAndDecodesCompressedJPEG() async throws {
        let raw = try Self.opaqueImage(width: 672, height: 420)
        #expect(raw.utType == nil)
        let fast = await PreviewImageCache.decodedCover(raw, CGSize(width: 672, height: 420))
        #expect(fast === raw, "an already-decoded raw bitmap that needs no scaling must return without copying")

        let compressed = try #require(PreviewImageCache.compressed(raw, quality: PreviewImageCache.defaultJPEGQuality))
        #expect(compressed.image.utType != nil)
        let decoded = await PreviewImageCache.decodedCover(compressed.image, CGSize(width: 672, height: 420))
        #expect(decoded !== compressed.image, "a compressed ImageIO picture must decode into a raw bitmap off main")
        #expect(decoded.utType == nil)
        #expect(decoded.width == 672 && decoded.height == 420)
    }

    @Test func horizontalTabCardRequestsRetinaSizeForWidenedCardAndUpgradesCache() throws {
        _ = NSApplication.shared
        var item = TabItem(
            id: TabID("gh-pr"),
            title: "fix(webviews): stop whole-transcript clip flicker",
            subtitle: "github.com/manaflow-ai/cmux/pull/86278/files",
            icon: .symbol("globe")
        )
        item.hover = TabHoverFacts(kind: .browser, activity: .idle, since: Date())
        let card = TabHoverCardView()
        card.configure(.tab(item))
        #expect(card.cardWidth > TabHoverCardView.restWidth, "long GitHub URL widens the hover card past restWidth")
        #expect(card.currentThumbnailSize.width > TabHoverCardView.thumbnailSize.width)

        let retina = TabHoverCardController.thumbnailPixelSize(cardSize: card.currentThumbnailSize, backingScale: 2)
        let restRetina = TabHoverCardController.thumbnailPixelSize(cardSize: TabHoverCardView.thumbnailSize, backingScale: 2)
        #expect(retina.width > restRetina.width)
        #expect(retina.width >= 500, "widened Retina tab hover card must request >= 500 physical px, got \(retina.width)")

        // Cache upgrades when target grows (e.g. narrow -> widened or 1x -> 2x Retina) and resets on invalidation.
        var cache = TabThumbnailCache()
        let lowRes = try Self.opaqueImage(width: 320, height: 200)
        let hiRes = try Self.opaqueImage(width: Int(retina.width), height: Int(retina.height))
        #expect(cache.needsUpgrade(for: item.id, targetPixelSize: restRetina))
        cache.insert(lowRes, for: item.id, requestedSize: restRetina)
        #expect(!cache.needsUpgrade(for: item.id, targetPixelSize: restRetina))
        #expect(cache.needsUpgrade(for: item.id, targetPixelSize: retina))
        cache.insert(hiRes, for: item.id, requestedSize: retina)
        #expect(!cache.needsUpgrade(for: item.id, targetPixelSize: retina))
        cache.remove(item.id)
        #expect(cache.needsUpgrade(for: item.id, targetPixelSize: restRetina))
    }

    @Test func verticalSidebarWorkspacePaneShapeRequestsRetinaTilePixels() {
        let left = TabID("ws-left")
        let right = TabID("ws-right")
        let single = SidebarPaneShape.pane(.init(kind: .browser, tab: left, focused: true))
        let split = SidebarPaneShape.split(
            axis: .horizontal, ratio: 0.5,
            .pane(.init(kind: .browser, tab: left, focused: true)),
            .pane(.init(kind: .terminal, tab: right))
        )

        let single2x = WorkspacePaneShapeView.pictureSizes(for: single, bounds: CGRect(x: 0, y: 0, width: 340, height: 64), scale: 2)
        #expect((single2x[left]?.width ?? 0) >= 678)
        #expect((single2x[left]?.height ?? 0) >= 160)

        let split2x = WorkspacePaneShapeView.pictureSizes(for: split, bounds: CGRect(x: 0, y: 0, width: 340, height: 64), scale: 2)
        #expect((split2x[left]?.width ?? 0) >= 336)
        #expect((split2x[right]?.width ?? 0) >= 336)

        let single3x = WorkspacePaneShapeView.pictureSizes(for: single, bounds: CGRect(x: 0, y: 0, width: 340, height: 64), scale: 3)
        #expect((single3x[left]?.width ?? 0) == 960, "3x Retina single tile caps cleanly at 960 px")
    }

    @Test func webkitSnapshotWidthAndTerminalLanczosCoverScaleAreCrispAndBounded() throws {
        // WebKit snapshotWidth is in points; WebKit multiplies by backingScaleFactor -> 960 physical px directly on GPU.
        #expect(WebKitTab.thumbnailSnapshotWidth(viewWidth: 1440, backingScale: 2) == 480)
        #expect(WebKitTab.thumbnailSnapshotWidth(viewWidth: 1440, backingScale: 3) == 320)
        #expect(WebKitTab.thumbnailSnapshotWidth(viewWidth: 1440, backingScale: 1) == 960)
        #expect(WebKitTab.thumbnailSnapshotWidth(viewWidth: 360, backingScale: 2) == 360)

        // Terminal Lanczos cover render covers 672x420 for a 1440x1800 portrait split pane without upscaling.
        let portrait = try Self.opaqueImage(width: 1440, height: 1800)
        let rendered = try #require(TerminalSnapshotRenderer.render(portrait, targetPixelSize: CGSize(width: 672, height: 420)))
        #expect(rendered.width == 672)
        #expect(rendered.height == 840)

        // Chromium thumbnail params use high-quality fast JPEG with zero viewport-emulating clip flags.
        #expect((CEFThumbnail.params["quality"] as? Int ?? 0) >= 90)
        #expect(CEFThumbnail.params["optimizeForSpeed"] as? Bool == true)
        #expect(CEFThumbnail.params["clip"] == nil && CEFThumbnail.params["captureBeyondViewport"] == nil)
    }

    @Test func tabContentCacheDeliversCrispRetinaPageThumbnail() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let cache = services.cache
        let tab = MockBrowserEngine().makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://github.com/manaflow-ai/cmux")))
        tab.snapshotPixelSize = CGSize(width: 1920, height: 1200)
        let key = tab.id.rawValue
        _ = cache.install(tab, for: key)
        defer { cache.browsers[key] = nil }
        cache.shownPages.insert(key)

        let target = CGSize(width: 672, height: 420)
        let image = try #require(await cache.previewImage(for: key, maxPixelSize: target))
        #expect(image.width >= 672 && image.height >= 420, "expected >= 672x420 Retina cover thumbnail, got \(image.width)x\(image.height)")
        #expect(PreviewImageCache.pagePixelSize == CGSize(width: 960, height: 960))
    }

    @Test func measureBeforeAfterResolutionAndHoverPipelineLatency() async throws {
        let clock = ContinuousClock()
        let source16x10 = try Self.opaqueImage(width: 2880, height: 1800)
        let sourcePortrait = try Self.opaqueImage(width: 1440, height: 1800)
        let targetCard = CGSize(width: 672, height: 420)
        let oldCard = CGSize(width: 352, height: 220)
        let iterations = 15

        // Resolution comparison (before aspect-fit into restWidth 352x220 vs after cover-fit into widened 672x420).
        let before16x10 = PreviewImageCache.fitted(source16x10, oldCard)
        let after16x10 = PreviewImageCache.coverFitted(source16x10, targetCard)
        let beforePortrait = PreviewImageCache.fitted(sourcePortrait, oldCard)
        let afterPortrait = PreviewImageCache.coverFitted(sourcePortrait, targetCard)
        #expect(after16x10.width > before16x10.width && after16x10.height > before16x10.height)
        #expect(afterPortrait.width > beforePortrait.width && afterPortrait.height > beforePortrait.height)

        // Latency: old double-downscale (2880x1800 -> 640x640 AND 2880x1800 -> target) vs new single-downscale (2880x1800 -> 960x960 -> coverFit).
        let tBeforeCapture = clock.now
        for _ in 0..<iterations {
            _ = PreviewImageCache.fitted(source16x10, CGSize(width: 640, height: 640))
            _ = PreviewImageCache.fitted(source16x10, targetCard)
        }
        let beforeCaptureMs = Double((clock.now - tBeforeCapture).components.attoseconds) / 1e15 + Double((clock.now - tBeforeCapture).components.seconds) * 1e3

        let tAfterCapture = clock.now
        for _ in 0..<iterations {
            let page = PreviewImageCache.fitted(source16x10, PreviewImageCache.pagePixelSize)
            _ = PreviewImageCache.coverFitted(page, targetCard)
        }
        let afterCaptureMs = Double((clock.now - tAfterCapture).components.attoseconds) / 1e15 + Double((clock.now - tAfterCapture).components.seconds) * 1e3

        // Latency: cached raw bitmap hover reuse (old always redrew via CGContext vs new decodedCover zero-copy fast path).
        let cachedRaw = after16x10
        let tBeforeReuse = clock.now
        for _ in 0..<iterations {
            let context = CGContext(data: nil, width: cachedRaw.width, height: cachedRaw.height, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: cachedRaw.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(cachedRaw, in: CGRect(x: 0, y: 0, width: cachedRaw.width, height: cachedRaw.height))
            _ = context?.makeImage()
        }
        let beforeReuseMs = Double((clock.now - tBeforeReuse).components.attoseconds) / 1e15 + Double((clock.now - tBeforeReuse).components.seconds) * 1e3

        let tAfterReuse = clock.now
        for _ in 0..<iterations {
            _ = await PreviewImageCache.decodedCover(cachedRaw, targetCard)
        }
        let afterReuseMs = Double((clock.now - tAfterReuse).components.attoseconds) / 1e15 + Double((clock.now - tAfterReuse).components.seconds) * 1e3

        print("HOVER-PREVIEW-BENCH 16x10 before=\(before16x10.width)x\(before16x10.height) after=\(after16x10.width)x\(after16x10.height) " +
              "portrait before=\(beforePortrait.width)x\(beforePortrait.height) after=\(afterPortrait.width)x\(afterPortrait.height) " +
              "capture_ms_per_op before=\(String(format: "%.2f", beforeCaptureMs / Double(iterations))) after=\(String(format: "%.2f", afterCaptureMs / Double(iterations))) " +
              "reuse_ms_per_op before=\(String(format: "%.3f", beforeReuseMs / Double(iterations))) after=\(String(format: "%.4f", afterReuseMs / Double(iterations)))")
        #expect(afterReuseMs < beforeReuseMs)
    }

    @Test func previewImageCacheStampedLookupReusesUnchangedTerminalAndInvalidatesOnChange() throws {
        let cache = PreviewImageCache(capacityBytes: 16 << 20)
        final class DummyOwner {}
        let owner1 = DummyOwner(), owner2 = DummyOwner()
        let img = try Self.opaqueImage(width: 672, height: 420)
        let small = CGSize(width: 400, height: 250)
        let large = CGSize(width: 672, height: 420)

        cache.insert(img, for: "t1", owner: ObjectIdentifier(owner1), generation: 5, requestedSize: small)
        #expect(cache.stampedImage(for: "t1", owner: ObjectIdentifier(owner1), generation: 5, covering: small) === img)
        #expect(cache.stampedImage(for: "t1", owner: ObjectIdentifier(owner1), generation: 6, covering: small) == nil, "generation change invalidates")
        #expect(cache.stampedImage(for: "t1", owner: ObjectIdentifier(owner2), generation: 5, covering: small) == nil, "new session owner invalidates")
        #expect(cache.stampedImage(for: "t1", owner: ObjectIdentifier(owner1), generation: 5, covering: large) == nil, "larger Retina target upgrades")

        cache.insert(img, for: "t1", owner: ObjectIdentifier(owner1), generation: 5, requestedSize: large)
        #expect(cache.stampedImage(for: "t1", owner: ObjectIdentifier(owner1), generation: 5, covering: large) === img)
        cache.remove("t1")
        #expect(cache.stampedImage(for: "t1", owner: ObjectIdentifier(owner1), generation: 5, covering: small) == nil)
    }
}
