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

    @Test func chatFontLoadsFromUnpackedAndDeflatedAgentPaneChunks() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chat-fonts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let interBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x00, 0x01, 0x00, 0x00, 0xDE, 0xAD])
        let robotoBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x00, 0x01, 0x00, 0x00, 0xBE, 0xEF])
        let cmuxSansBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x11, 0x22, 0x33, 0x44])
        let cmuxSansCandyBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x55, 0x66, 0x77, 0x88])

        let interChunk = Data("var C=\"data:font/woff2;base64,\(interBytes.base64EncodedString())\";export{C as default};\n".utf8)
        try interChunk.write(to: folder.appendingPathComponent("Inter-latin-wght-TSAU3DG7.js"))

        let robotoChunk = Data("var R=\"data:font/woff2;base64,\(robotoBytes.base64EncodedString())\";export{R as default};\n".utf8)
        let robotoDeflated = try (robotoChunk as NSData).compressed(using: .zlib) as Data
        try robotoDeflated.write(to: folder.appendingPathComponent("Roboto-latin-wght-QMAGORMM.js.deflate"))

        // Prefix disambiguation: a shorter stem must not match a longer hyphenated font name.
        try Data("var A=\"data:font/woff2;base64,\(cmuxSansBytes.base64EncodedString())\";export{A as default};\n".utf8)
            .write(to: folder.appendingPathComponent("cmuxSans-latin-wght-XJGSSLY6.js"))
        try Data("var B=\"data:font/woff2;base64,\(cmuxSansCandyBytes.base64EncodedString())\";export{B as default};\n".utf8)
            .write(to: folder.appendingPathComponent("cmuxSansCandy-latin-wght-V46AYX7M.js"))
        // Non-WOFF2 payload must be refused.
        try Data("var Bad=\"data:font/woff2;base64,\(Data("not-woff2".utf8).base64EncodedString())\";export{Bad as default};\n".utf8)
            .write(to: folder.appendingPathComponent("Broken-latin-wght-AAAA1111.js"))

        let source = SettingsBackdropThumbnails(
            choices: [],
            userImages: nil,
            chatFonts: SettingsChatFonts { folder }
        )

        // Route check through PageSchemeHandler for cmux.settings.
        let interURL = try #require(URL(string: "cmux-page://cmux.settings/chat-font/Inter-latin-wght.woff2"))
        guard case let .dynamic(interReq) = PageSchemeHandler.route(for: interURL, page: .settings, root: folder) else {
            Issue.record("chat-font/<name>.woff2 is not a dynamic resource")
            return
        }
        let inter = try #require(await source.resource(for: interReq))
        #expect(inter.mimeType == "font/woff2")
        #expect(inter.data == interBytes)

        // Packed .js.deflate chunk inflates and decodes identically.
        let robotoURL = try #require(URL(string: "cmux-page://cmux.settings/chat-font/Roboto-latin-wght.woff2"))
        guard case let .dynamic(robotoReq) = PageSchemeHandler.route(for: robotoURL, page: .settings, root: folder) else {
            Issue.record("chat-font/Roboto-latin-wght.woff2 is not a dynamic resource")
            return
        }
        let roboto = try #require(await source.resource(for: robotoReq))
        #expect(roboto.mimeType == "font/woff2")
        #expect(roboto.data == robotoBytes)

        // Disambiguation & caching.
        let sansReq = PageResourceRequest(prefix: SettingsChatFonts.prefix, path: ["cmuxSans-latin-wght.woff2"],
                                          url: URL(string: "cmux-page://cmux.settings/chat-font/cmuxSans-latin-wght.woff2")!)
        let candyReq = PageResourceRequest(prefix: SettingsChatFonts.prefix, path: ["cmuxSansCandy-latin-wght.woff2"],
                                           url: URL(string: "cmux-page://cmux.settings/chat-font/cmuxSansCandy-latin-wght.woff2")!)
        #expect(try #require(await source.resource(for: sansReq)).data == cmuxSansBytes)
        #expect(try #require(await source.resource(for: candyReq)).data == cmuxSansCandyBytes)
        #expect(source.cache["chat-font/Inter-latin-wght.woff2"] == interBytes)

        // Security & negative checks: traversal, non-woff2 extension, invalid magic, missing font.
        for bad in ["../Inter-latin-wght.woff2", "Inter-latin-wght.js", "Broken-latin-wght.woff2", "Missing-latin-wght.woff2", "cmuxSans.woff2"] {
            let req = PageResourceRequest(prefix: SettingsChatFonts.prefix, path: [bad],
                                          url: URL(string: "cmux-page://cmux.settings/chat-font/invalid")!)
            #expect(await source.resource(for: req) == nil, "expected nil for \(bad)")
        }
    }
}
