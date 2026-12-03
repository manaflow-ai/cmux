import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBridge
@testable import CmuxNextBrowser
import CmuxNextTabs
import Foundation
import Testing

/// Leo 2026-11-22, of a background GitHub tab's hover card showing an empty frame with a globe: "hm. if the
/// previews dont show up, what's the point?". Every hover picture lived in memory only, so after a relaunch (and
/// for a page never on screen in this run) a tab that had loaded before had no picture. The detector: a tab
/// pictured once has a picture on its card after the in-memory pictures are gone and the app opened again.
@MainActor @Suite(.serialized) struct TabSnapshotStoreTests {
    private static func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "tab-snapshots-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aKeptPictureOutlivesARelaunch() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = TabSnapshotStore(directory: folder)
        await first.loaded()
        await first.keep(try NewTabHoverPreviewTests.striped(), for: "tab-1")?.value
        #expect(first.has("tab-1"))

        let reopened = TabSnapshotStore(directory: folder)
        await reopened.loaded()
        #expect(reopened.has("tab-1"), "the picture kept before the relaunch was not found")
        let image = await reopened.image(for: "tab-1", maxPixelSize: CGSize(width: 320, height: 200))
        #expect(image != nil, "the kept picture did not read back")
        #expect(!reopened.has("tab-2"))
    }

    @Test func aFlatPictureIsNeverKept() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TabSnapshotStore(directory: folder)
        await store.loaded()
        await store.keep(try NewTabHoverPreviewTests.flat(), for: "tab")?.value
        #expect(!store.has("tab"), "a flat capture (a page that had not painted) was kept")
        // Nor does one replace a real picture.
        await store.keep(try NewTabHoverPreviewTests.striped(), for: "tab")?.value
        await store.keep(try NewTabHoverPreviewTests.flat(), for: "tab")?.value
        let image = try #require(await store.image(for: "tab", maxPixelSize: CGSize(width: 64, height: 40)))
        #expect(ThumbnailStats.measured(image)?.isBlank == false, "a flat capture replaced the real picture")
    }

    @Test func theOldestPicturesGoPastTheBudget() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let probe = TabSnapshotStore(directory: nil)
        await probe.keep(try Self.noise(seed: 99), for: "probe")?.value
        let one = probe.keptBytes
        try #require(one > 0)
        // Room for two pictures and a half.
        let store = TabSnapshotStore(directory: folder, capacityBytes: one * 5 / 2)
        await store.loaded()
        for index in 0..<6 {
            await store.keep(try Self.noise(seed: index), for: "tab-\(index)")?.value
        }
        #expect(store.has("tab-5"), "the newest picture went")
        #expect(!store.has("tab-0"), "the oldest picture stayed past the budget")
        #expect(store.keptBytes <= one * 5 / 2)
        try await NewTabHoverPreviewTests.until { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count).map { $0 < 6 } ?? false }
    }

    /// A picture JPEG cannot shrink much (every picture about the same size).
    private static func noise(seed: Int) throws -> CGImage {
        let width = 320, height = 200
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        var state = UInt64(seed &+ 1) &* 0x9E37_79B9_7F4A_7C15
        for y in stride(from: 0, to: height, by: 4) {
            for x in stride(from: 0, to: width, by: 4) {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let gray = CGFloat((state >> 33) & 0xFF) / 255
                context.setFillColor(CGColor(red: gray, green: 1 - gray, blue: gray / 2, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: 4, height: 4))
            }
        }
        return try #require(context.makeImage())
    }

    /// The whole path a hover takes: a browser tab pictured once (its leave picture) shows that picture on its card
    /// after a relaunch, when no live picture exists, and its card opens with the picture frame.
    @Test func aTabThatLoadedBeforeHasItsPictureAfterARelaunch() async throws {
        _ = NSApplication.shared
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let services = AppServices(environment: AppEnvironment.current([:]))
        let page = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory()).makeWebKitTab()
        defer { page.close() }
        let key = "page"
        services.cache.install(page, for: key)
        defer { services.cache.browsers[key] = nil }
        page.load(try #require(URL(string: "data:text/html,<h1>cmux</h1>")))
        try await NewTabHoverPreviewTests.until { page.state.url?.scheme == "data" }
        let size = CGSize(width: 320, height: 200)

        let before = TabPreviewSource(cache: services.cache, pages: services.pages, snapshots: TabSnapshotStore(directory: folder))
        await before.snapshots.loaded()
        #expect(!before.hasPreview(for: TabID(key)), "a tab never pictured claimed a picture: its card would show an empty frame")
        services.cache.pageThumbnails.insert(try NewTabHoverPreviewTests.striped(), for: key)
        #expect(await before.previewImage(for: TabID(key), maxPixelSize: size) != nil)
        try await NewTabHoverPreviewTests.until { before.snapshots.has(key) }
        try await NewTabHoverPreviewTests.until { (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) == 1 }

        // The relaunch: no picture in memory, a new store over the same folder.
        services.cache.pageThumbnails.remove(key)
        services.cache.previews.remove(key)
        let after = TabPreviewSource(cache: services.cache, pages: services.pages, snapshots: TabSnapshotStore(directory: folder))
        await after.snapshots.loaded()
        #expect(after.hasPreview(for: TabID(key)), "a tab that loaded before opened its card without the picture frame")
        #expect(await after.previewImage(for: TabID(key), maxPixelSize: size) != nil,
                "a tab that loaded before showed the placeholder after a relaunch")
    }
}
