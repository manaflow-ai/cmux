import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextPages
import Foundation
import Testing

/// The Settings page's wallpaper tiles load `backdrop/<id>` with the id percent encoded twice
/// (`encodeURIComponent` of `encodeURIComponent`): the scheme router decodes the path before
/// splitting it, so a macOS wallpaper's id, `system:/System/Library/…`, stays one component.
@MainActor
struct SettingsBackdropThumbnailsTests {
    @Test func aSystemWallpaperTileGetsItsThumbnail() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("backdrop-thumbnails-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let picture = folder.appendingPathComponent("Blue Hour.png")
        let image = NSImage(size: NSSize(width: 32, height: 20), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        try #require(SettingsBackdropThumbnails.thumbnail(image)?.pngData()).write(to: picture)
        let selection = BackdropSelection.system(path: picture.path)
        let source = SettingsBackdropThumbnails(choices: [selection], userImages: nil)

        // As the page spells it: `encodeURIComponent` twice.
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.!~*'()"))
        let once = try #require(selection.id.addingPercentEncoding(withAllowedCharacters: allowed))
        let id = try #require(once.addingPercentEncoding(withAllowedCharacters: allowed))
        let url = try #require(URL(string: "cmux-page://cmux.settings/\(SettingsBackdropThumbnails.prefix)/\(id)"))
        guard case let .dynamic(request) = PageSchemeHandler.route(for: url, page: .settings, root: folder) else {
            Issue.record("backdrop/<id> is not a dynamic resource")
            return
        }
        let png = try #require(await source.resource(for: request))
        #expect(png.mimeType == "image/png")
        #expect(png.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    @Test func iconCacheIsBoundedByMaxCacheEntries() async throws {
        var fetchCount = 0
        let sample = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let source = SettingsBackdropThumbnails(choices: [], userImages: nil) { _ in
            fetchCount += 1
            return sample
        }
        let overflow = 25
        let total = SettingsBackdropThumbnails.maxCacheEntries + overflow
        for i in 0..<total {
            let ref = "ref-\(i)"
            let req = PageResourceRequest(prefix: SettingsIconAssets.prefix, path: [ref],
                                          url: URL(string: "cmux-page://cmux.settings/\(SettingsIconAssets.prefix)/\(ref)")!)
            let resource = try #require(await source.resource(for: req))
            #expect(resource.mimeType == "image/png")
            #expect(resource.data == sample)
            #expect(source.cache.count <= SettingsBackdropThumbnails.maxCacheEntries)
        }
        #expect(source.cache.count == overflow)
        let fetchesAfterFill = fetchCount
        let cachedReq = PageResourceRequest(prefix: SettingsIconAssets.prefix, path: ["ref-\(total - 1)"],
                                            url: URL(string: "cmux-page://cmux.settings/\(SettingsIconAssets.prefix)/ref-\(total - 1)")!)
        let hit = try #require(await source.resource(for: cachedReq))
        #expect(hit.data == sample)
        #expect(fetchCount == fetchesAfterFill)
    }
}
