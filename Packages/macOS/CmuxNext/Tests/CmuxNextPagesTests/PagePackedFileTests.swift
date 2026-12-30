import Foundation
import CmuxNextCompat
@testable import CmuxNextPages
import Testing

/// Settings ships packed (CMUX-570, app size): its entry and the chunks only it loads are
/// `pages/__shared/<name>.js.deflate`, and the page handler serves them inflated on every open.
@Suite(.serialized)
struct PagePackedFileTests {
    /// `export const settings = "packed by node";\n` as node's `deflateRawSync(level: 9)` writes it
    /// (pack-pages.mjs), so the format the builder writes is the one the app reads.
    static let nodeDeflated = "S60oyC8qUUjOzysuUShOLSnJzEsvVrBVUCpITM5OTVFIqlTIy09JVbLmAgA="
    /// `export const packed = "xz by python";\n` as Python's `lzma.FORMAT_XZ` writes it.
    static let pythonXZ = "/Td6WFoAAATm1rRGAgAhAQAAAAA3J5fWAQAlZXhwb3J0IGNvbnN0IHBhY2tlZCA9ICJ4eiBieSBweXRob24iOwoAAABlhfo+8XFEVAABPiarK06zH7bzfQEAAAAABFla"

    @Test func inflatesWhatTheBuilderWrites() throws {
        let stored = try #require(Data(base64Encoded: Self.nodeDeflated))
        #expect(PagePackedFile.inflate(stored) == Data("export const settings = \"packed by node\";\n".utf8))
        #expect(PagePackedFile.inflate(Data([0xff, 0xff, 0xff, 0xff])) == nil)

        let xzStored = try #require(Data(base64Encoded: Self.pythonXZ))
        #expect(PagePackedFile.decompressXZ(xzStored) == Data("export const packed = \"xz by python\";\n".utf8))
        #expect(PagePackedFile.decompressXZ(Data()) == nil)
        #expect(PagePackedFile.decompressXZ(Data([0xfd, 0x37, 0x7a, 0x58, 0xff])) == nil)
    }

    @Test @MainActor func opensSettingsFromItsPackedFormColdThenWarm() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let pages = temp.appendingPathComponent("pages", isDirectory: true)
        let root = pages.appendingPathComponent("settings", isDirectory: true)
        let shared = pages.appendingPathComponent("__shared", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try Data(#"<script type="module">import "../__shared/page-settings.js";</script>"#.utf8)
            .write(to: root.appendingPathComponent("index.html"))
        // About the size of the real Settings entry (pack-pages.mjs's page-settings.js).
        var source = ""
        for line in 0..<40_000 { source += "export const row\(line) = { id: \(line), label: \"Setting \(line)\" };\n" }
        let entry = Data(source.utf8)
        let packed = try (entry as NSData).compressed(using: .zlib) as Data
        try packed.write(to: shared.appendingPathComponent("page-settings.js" + PagePackedFile.suffix))
        try #require(Data(base64Encoded: Self.nodeDeflated))
            .write(to: shared.appendingPathComponent("chunk-settings.js" + PagePackedFile.suffix))
        #expect(!FileManager.default.fileExists(atPath: shared.appendingPathComponent("page-settings.js").path))

        let handler = PageSchemeHandler(page: .settings, root: root, devServer: nil)
        handler.liveOverride = { .init(server: nil, overlay: nil) }
        let document = try #require(URL(string: "cmux-page://cmux.settings/index.html"))
        let entryURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/page-settings.js"))
        let chunkURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/chunk-settings.js"))

        let clock = ContinuousClock()
        let coldStart = clock.now
        let page = try #require(await handler.reply(to: document))
        let cold = try #require(await handler.reply(to: entryURL))
        let chunk = try #require(await handler.reply(to: chunkURL))
        let coldTime = clock.now - coldStart
        #expect(String(decoding: page.body, as: UTF8.self).contains("../__shared/page-settings.js"))
        #expect(cold.body == entry)
        #expect(cold.response.value(forHTTPHeaderField: "Content-Type") == "text/javascript")
        #expect(chunk.body == Data("export const settings = \"packed by node\";\n".utf8))

        // Warm: the second open inflates the same bytes again, from a packed copy the system has read.
        let warmStart = clock.now
        let warm = try #require(await handler.reply(to: entryURL))
        let warmTime = clock.now - warmStart
        #expect(warm.body == entry)
        print("PagePackedFileTests: Settings entry \(entry.count) bytes, packed \(packed.count); "
            + "cold open \(coldTime), warm \(warmTime)")

        // A file with neither form is still a 404, and a copy that does not inflate is never served.
        let missing = try #require(URL(string: "cmux-page://cmux.settings/__shared/missing.js"))
        #expect(await handler.reply(to: missing)?.response.statusCode != 200)
        try Data([0xff, 0xff, 0xff, 0xff]).write(to: shared.appendingPathComponent("broken.js" + PagePackedFile.suffix))
        let broken = try #require(URL(string: "cmux-page://cmux.settings/__shared/broken.js"))
        #expect(await handler.reply(to: broken)?.response.statusCode != 200)
    }

    @Test @MainActor func liveChromiumResourceServesSplitWebLocalesFromActiveLanguagePack() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            Bundle.deactivateLanguagePack()
            try? FileManager.default.removeItem(at: temp)
        }
        let bundleName = "CmuxNext_CmuxNextPages.bundle"
        let appRoot = temp.appendingPathComponent("app/Contents/Resources/\(bundleName)/Contents/Resources/pages/settings", isDirectory: true)
        try FileManager.default.createDirectory(at: appRoot.appendingPathComponent("locales"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appRoot.appendingPathComponent("pane-locales"), withIntermediateDirectories: true)
        let enBody = Data("window.__home = \"en\";\n".utf8)
        let enPacked = try (enBody as NSData).compressed(using: .zlib) as Data
        try enPacked.write(to: appRoot.appendingPathComponent("locales/en.js" + PagePackedFile.suffix))

        let packRoot = temp.appendingPathComponent("pack", isDirectory: true)
        let packBundle = packRoot.appendingPathComponent(bundleName, isDirectory: true)
        let packPage = packBundle.appendingPathComponent("Contents/Resources/pages/settings", isDirectory: true)
        try FileManager.default.createDirectory(at: packPage.appendingPathComponent("locales"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: packPage.appendingPathComponent("pane-locales"), withIntermediateDirectories: true)
        try Data("<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>test.pages</string></dict></plist>".utf8)
            .write(to: packBundle.appendingPathComponent("Contents/Info.plist"))
        let deHome = Data("window.__home = \"de\";\n".utf8)
        let dePane = Data("window.__homePane = \"de\";\n".utf8)
        try deHome.write(to: packPage.appendingPathComponent("locales/de.js"))
        try dePane.write(to: packPage.appendingPathComponent("pane-locales/de.js"))

        let enURL = try #require(URL(string: "cmux-page://cmux.settings/locales/en.js"))
        let deURL = try #require(URL(string: "cmux-page://cmux.settings/locales/de.js"))
        let dePaneURL = try #require(URL(string: "cmux-page://cmux.settings/pane-locales/de.js"))

        // Before activating a pack: bundled English inflates, split German is 404.
        let enAnswer = await PageWebView.liveChromiumResource(enURL, range: nil, page: .settings, root: appRoot, bundledOnly: true)
        #expect(enAnswer.status == 200)
        #expect(enAnswer.mimeType == "text/javascript")
        #expect(enAnswer.body == enBody)
        #expect(await PageWebView.liveChromiumResource(deURL, range: nil, page: .settings, root: appRoot, bundledOnly: true).status == 404)

        // After activating the German pack: both locales/de.js and pane-locales/de.js serve 200.
        Bundle.activateLanguagePack(root: packRoot)
        let deAnswer = await PageWebView.liveChromiumResource(deURL, range: nil, page: .settings, root: appRoot, bundledOnly: true)
        #expect(deAnswer.status == 200)
        #expect(deAnswer.mimeType == "text/javascript")
        #expect(deAnswer.body == deHome)
        let dePaneAnswer = await PageWebView.liveChromiumResource(dePaneURL, range: nil, page: .settings, root: appRoot, bundledOnly: true)
        #expect(dePaneAnswer.status == 200)
        #expect(dePaneAnswer.mimeType == "text/javascript")
        #expect(dePaneAnswer.body == dePane)
    }

    private static func makeArchive(_ entries: [(String, Data)]) -> Data {
        let sorted = entries.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
        let tableEnd = 12 + sorted.count * 16
        let namesTotal = sorted.reduce(0) { $0 + $1.0.utf8.count }
        var out = Data("CMUXPK01".utf8)
        func appendLE32(_ value: Int) {
            var le = UInt32(value).littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        appendLE32(sorted.count)
        var nameCursor = tableEnd
        var dataCursor = tableEnd + namesTotal
        for (name, payload) in sorted {
            appendLE32(nameCursor)
            appendLE32(name.utf8.count)
            appendLE32(dataCursor)
            appendLE32(payload.count)
            nameCursor += name.utf8.count
            dataCursor += payload.count
        }
        for (name, _) in sorted { out.append(Data(name.utf8)) }
        for (_, payload) in sorted { out.append(payload) }
        return out
    }

    @Test @MainActor func servesSharedChunksFromIndexedArchiveAndEnforcesPrecedence() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let pages = temp.appendingPathComponent("pages", isDirectory: true)
        let root = pages.appendingPathComponent("settings", isDirectory: true)
        let shared = pages.appendingPathComponent("__shared", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)

        let jsBody = Data("export const archived = 42;\n".utf8)
        let cssBody = Data(".settings-card{display:flex}\n".utf8)
        let jsDeflated = try (jsBody as NSData).compressed(using: .zlib) as Data
        let cssDeflated = try (cssBody as NSData).compressed(using: .zlib) as Data
        let staleDeflated = try (Data("stale".utf8) as NSData).compressed(using: .zlib) as Data

        let archive = Self.makeArchive([
            ("page-settings.js", jsDeflated),
            ("page-settings.css", cssDeflated),
            ("override.js", staleDeflated),
            ("raw.js", staleDeflated),
            ("corrupt.js", Data([0xff, 0xff, 0xff, 0xff])),
        ])
        try archive.write(to: shared.appendingPathComponent(PagePackedFile.archiveName))
        let freshDeflated = try (Data("export const fromDeflate = 1;".utf8) as NSData).compressed(using: .zlib) as Data
        try freshDeflated.write(to: shared.appendingPathComponent("override.js" + PagePackedFile.suffix))
        try Data("export const fromRaw = 1;".utf8).write(to: shared.appendingPathComponent("raw.js"))

        let handler = PageSchemeHandler(page: .settings, root: root, devServer: nil)
        handler.liveOverride = { .init(server: nil, overlay: nil) }

        let jsURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/page-settings.js"))
        let jsReply = try #require(await handler.reply(to: jsURL))
        #expect(jsReply.body == jsBody)
        #expect(jsReply.response.value(forHTTPHeaderField: "Content-Type") == "text/javascript")

        let cssURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/page-settings.css"))
        let cssReply = try #require(await handler.reply(to: cssURL))
        #expect(cssReply.body == cssBody)
        #expect(cssReply.response.value(forHTTPHeaderField: "Content-Type") == "text/css")

        // Precedence: raw > sibling .deflate > chunks.pack
        let overrideURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/override.js"))
        let overrideReply = try #require(await handler.reply(to: overrideURL))
        #expect(overrideReply.body == Data("export const fromDeflate = 1;".utf8))
        let rawURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/raw.js"))
        let rawReply = try #require(await handler.reply(to: rawURL))
        #expect(rawReply.body == Data("export const fromRaw = 1;".utf8))

        // Direct archive requests, missing entries, and corrupt payloads are refused.
        let archiveURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/chunks.pack"))
        #expect(PageSchemeHandler.route(for: archiveURL, page: .settings, root: root) == nil)
        #expect(PagePackedFile.read(shared.appendingPathComponent(PagePackedFile.archiveName)) == nil)
        let missingURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/missing.js"))
        #expect(await handler.reply(to: missingURL)?.response.statusCode != 200)
        let corruptURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/corrupt.js"))
        #expect(await handler.reply(to: corruptURL)?.response.statusCode != 200)
    }

    @Test func rejectsCorruptAndEscapingChunkArchives() throws {
        #expect(PagePackedFile.lookupArchive(Data(), name: "a.js") == nil)
        #expect(PagePackedFile.lookupArchive(Data("BADMAGIC0000".utf8), name: "a.js") == nil)
        var zeroCount = Data("CMUXPK01".utf8)
        zeroCount.append(contentsOf: [0, 0, 0, 0])
        #expect(PagePackedFile.lookupArchive(zeroCount, name: "a.js") == nil)

        // Symlinked chunks.pack pointing outside __shared must never be followed.
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let shared = temp.appendingPathComponent("__shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let secretPayload = try (Data("secret".utf8) as NSData).compressed(using: .zlib) as Data
        let outsideArchive = temp.appendingPathComponent("outside.pack")
        try Self.makeArchive([("secret.js", secretPayload)]).write(to: outsideArchive)
        try FileManager.default.createSymbolicLink(
            at: shared.appendingPathComponent(PagePackedFile.archiveName),
            withDestinationURL: outsideArchive
        )
        #expect(PagePackedFile.read(shared.appendingPathComponent("secret.js")) == nil)
    }

    @Test @MainActor func servesXZPackedSiblingsAndArchiveEntriesAndRefusesDirectXZ() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let pages = temp.appendingPathComponent("pages", isDirectory: true)
        let root = pages.appendingPathComponent("settings", isDirectory: true)
        let shared = pages.appendingPathComponent("__shared", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)

        let siblingBody = Data(".pane{color:green}\n".utf8)
        let siblingXZ = try (siblingBody as NSData).compressed(using: .lzma) as Data
        try siblingXZ.write(to: shared.appendingPathComponent("sibling.css" + PagePackedFile.xzSuffix))

        let archiveBody = Data("export const packed = \"xz by python\";\n".utf8)
        let archiveXZ = try #require(Data(base64Encoded: Self.pythonXZ))
        let archive = Self.makeArchive([
            ("page-xz.js" + PagePackedFile.xzSuffix, archiveXZ),
            ("corrupt-xz.js" + PagePackedFile.xzSuffix, Data([0xfd, 0x37, 0x7a, 0x58, 0xff])),
        ])
        try archive.write(to: shared.appendingPathComponent(PagePackedFile.archiveName))

        let handler = PageSchemeHandler(page: .settings, root: root, devServer: nil)
        handler.liveOverride = { .init(server: nil, overlay: nil) }

        let cssURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/sibling.css"))
        let cssReply = try #require(await handler.reply(to: cssURL))
        #expect(cssReply.body == siblingBody)
        #expect(cssReply.response.value(forHTTPHeaderField: "Content-Type") == "text/css")

        let jsURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/page-xz.js"))
        let jsReply = try #require(await handler.reply(to: jsURL))
        #expect(jsReply.body == archiveBody)
        #expect(jsReply.response.value(forHTTPHeaderField: "Content-Type") == "text/javascript")

        let directXZ = try #require(URL(string: "cmux-page://cmux.settings/__shared/sibling.css.xz"))
        #expect(PageSchemeHandler.route(for: directXZ, page: .settings, root: root) == nil)
        #expect(PagePackedFile.read(shared.appendingPathComponent("sibling.css" + PagePackedFile.xzSuffix)) == nil)

        let corruptURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/corrupt-xz.js"))
        #expect(await handler.reply(to: corruptURL)?.response.statusCode != 200)
    }

    private static func makeSolidArchiveV2(
        solidEntries: [(String, Int, Int, Int)],
        blocks: [(Data, Int)],
        standalone: [(String, Data)]
    ) -> Data {
        struct Rec {
            let name: String
            let isStandalone: Bool
            let blockIdx: UInt32
            let off: UInt32
            let len: UInt32
            let payload: Data
        }
        var recs: [Rec] = solidEntries.map {
            Rec(name: $0.0, isStandalone: false, blockIdx: UInt32($0.1), off: UInt32($0.2), len: UInt32($0.3), payload: Data())
        } + standalone.map {
            Rec(name: $0.0, isStandalone: true, blockIdx: UInt32.max, off: 0, len: UInt32($0.1.count), payload: $0.1)
        }
        recs.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }

        var out = Data("CMUXPK02".utf8)
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        appendLE32(UInt32(recs.count))
        appendLE32(UInt32(blocks.count))
        var cursor = UInt32(16 + recs.count * 20 + blocks.count * 12)
        var nameOffs: [UInt32] = []
        for r in recs {
            nameOffs.append(cursor)
            cursor += UInt32(r.name.utf8.count)
        }
        var blockOffs: [UInt32] = []
        for (comp, _) in blocks {
            blockOffs.append(cursor)
            cursor += UInt32(comp.count)
        }
        var standaloneOffs: [UInt32] = []
        for r in recs {
            if r.isStandalone {
                standaloneOffs.append(cursor)
                cursor += UInt32(r.payload.count)
            } else {
                standaloneOffs.append(0)
            }
        }
        for (idx, r) in recs.enumerated() {
            appendLE32(nameOffs[idx])
            appendLE32(UInt32(r.name.utf8.count))
            appendLE32(r.blockIdx)
            appendLE32(r.isStandalone ? standaloneOffs[idx] : r.off)
            appendLE32(r.len)
        }
        for (idx, (comp, rawLen)) in blocks.enumerated() {
            appendLE32(blockOffs[idx])
            appendLE32(UInt32(comp.count))
            appendLE32(UInt32(rawLen))
        }
        for r in recs { out.append(Data(r.name.utf8)) }
        for (comp, _) in blocks { out.append(comp) }
        for r in recs where r.isStandalone { out.append(r.payload) }
        return out
    }

    @Test @MainActor func servesSolidV2ArchiveEntriesAndRejectsCorruptSlices() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let pages = temp.appendingPathComponent("pages", isDirectory: true)
        let root = pages.appendingPathComponent("settings", isDirectory: true)
        let shared = pages.appendingPathComponent("__shared", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)

        let solidA = Data("export const solidA = 1;\n".utf8)
        let solidB = Data(".solid{color:blue}\n".utf8)
        var solidRaw = Data()
        solidRaw.append(solidA)
        solidRaw.append(solidB)
        let solidXZ = try (solidRaw as NSData).compressed(using: .lzma) as Data
        let hotBody = Data("export const hot = true;\n".utf8)
        let hotDeflate = try (hotBody as NSData).compressed(using: .zlib) as Data

        let archive = Self.makeSolidArchiveV2(
            solidEntries: [
                ("solid-a.js", 0, 0, solidA.count),
                ("solid-b.css", 0, solidA.count, solidB.count),
                ("bad-range.js", 0, 10, 999),
                ("corrupt-blk.js", 1, 0, 4),
            ],
            blocks: [
                (solidXZ, solidRaw.count),
                (Data([0xfd, 0x37, 0x7a, 0x58, 0xff]), 4),
            ],
            standalone: [("hot.js", hotDeflate)]
        )
        try archive.write(to: shared.appendingPathComponent(PagePackedFile.archiveName))

        let handler = PageSchemeHandler(page: .settings, root: root, devServer: nil)
        handler.liveOverride = { .init(server: nil, overlay: nil) }

        let hotURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/hot.js"))
        let hotReply = try #require(await handler.reply(to: hotURL))
        #expect(hotReply.body == hotBody)
        let aURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/solid-a.js"))
        let aReply = try #require(await handler.reply(to: aURL))
        #expect(aReply.body == solidA)
        #expect(aReply.response.value(forHTTPHeaderField: "Content-Type") == "text/javascript")
        let bURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/solid-b.css"))
        let bReply = try #require(await handler.reply(to: bURL))
        #expect(bReply.body == solidB)
        #expect(bReply.response.value(forHTTPHeaderField: "Content-Type") == "text/css")

        let badRangeURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/bad-range.js"))
        #expect(await handler.reply(to: badRangeURL)?.response.statusCode != 200)
        let corruptURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/corrupt-blk.js"))
        #expect(await handler.reply(to: corruptURL)?.response.statusCode != 200)
        let missingURL = try #require(URL(string: "cmux-page://cmux.settings/__shared/missing.js"))
        #expect(await handler.reply(to: missingURL)?.response.statusCode != 200)
    }
}
