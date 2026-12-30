import Foundation
import Testing
import WebKit
@testable import CmuxNextPages

@MainActor
struct ChatFontChunkReaderTests {
    @Test func readsUnpackedAndDeflatedChunksAndRejectsInvalidRequests() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-font-reader-\(UUID().uuidString)", isDirectory: true)
        let chunks = root.appendingPathComponent("chunks", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let interBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x00, 0x01, 0x00, 0x00, 0xDE, 0xAD])
        let robotoBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x00, 0x01, 0x00, 0x00, 0xBE, 0xEF])
        let cmuxSansBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x11, 0x22, 0x33, 0x44])
        let cmuxSansCandyBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x55, 0x66, 0x77, 0x88])

        try Data("var C=\"data:font/woff2;base64,\(interBytes.base64EncodedString())\";export{C as default};\n".utf8)
            .write(to: chunks.appendingPathComponent("Inter-latin-wght-TSAU3DG7.js"))

        let robotoChunk = Data("var R=\"data:font/woff2;base64,\(robotoBytes.base64EncodedString())\";export{R as default};\n".utf8)
        let robotoDeflated = try (robotoChunk as NSData).compressed(using: .zlib) as Data
        try robotoDeflated.write(to: chunks.appendingPathComponent("Roboto-latin-wght-QMAGORMM.js.deflate"))

        try Data("var A=\"data:font/woff2;base64,\(cmuxSansBytes.base64EncodedString())\";export{A as default};\n".utf8)
            .write(to: chunks.appendingPathComponent("cmuxSans-latin-wght-XJGSSLY6.js"))
        try Data("var B=\"data:font/woff2;base64,\(cmuxSansCandyBytes.base64EncodedString())\";export{B as default};\n".utf8)
            .write(to: chunks.appendingPathComponent("cmuxSansCandy-latin-wght-V46AYX7M.js"))
        try Data("var Bad=\"data:font/woff2;base64,\(Data("not-woff2".utf8).base64EncodedString())\";export{Bad as default};\n".utf8)
            .write(to: chunks.appendingPathComponent("Broken-latin-wght-AAAA1111.js"))

        let escapedTarget = outside.appendingPathComponent("Escape-latin-wght-EEEE1111.js")
        try Data("var E=\"data:font/woff2;base64,\(interBytes.base64EncodedString())\";export{E as default};\n".utf8)
            .write(to: escapedTarget)
        try FileManager.default.createSymbolicLink(at: chunks.appendingPathComponent("Escape-latin-wght-EEEE1111.js"), withDestinationURL: escapedTarget)

        let reader = ChatFontChunkReader(chunksDirectory: chunks)
        #expect(await reader.readFont(named: "Inter-latin-wght.woff2") == interBytes)
        #expect(await reader.readFont(named: "Roboto-latin-wght.woff2") == robotoBytes)
        #expect(await reader.readFont(named: "cmuxSans-latin-wght.woff2") == cmuxSansBytes)
        #expect(await reader.readFont(named: "cmuxSansCandy-latin-wght.woff2") == cmuxSansCandyBytes)

        for bad in [
            "../Inter-latin-wght.woff2",
            "Inter-latin-wght.js",
            "Broken-latin-wght.woff2",
            "Escape-latin-wght.woff2",
            "Missing-latin-wght.woff2",
            "cmuxSans.woff2",
        ] {
            #expect(await reader.readFont(named: bad) == nil, "expected nil for \(bad)")
        }
    }

    @Test func schemeHandlerPinsChatFontsToWebViewUpdateAndScopesCache() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("chat-font-pin-\(UUID().uuidString)", isDirectory: true)
        let pagesRoot = base.appendingPathComponent("bundled/pages/settings", isDirectory: true)
        let bundledAgent = base.appendingPathComponent("bundled/agent-pane", isDirectory: true)
        let updateV1 = base.appendingPathComponent("updates/v1", isDirectory: true)
        let updateV2 = base.appendingPathComponent("updates/v2", isDirectory: true)
        let agentRel = "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
        let pagesRel = "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"

        for dir in [
            pagesRoot,
            bundledAgent.appendingPathComponent("chunks", isDirectory: true),
            updateV1.appendingPathComponent(pagesRel + "/settings", isDirectory: true),
            updateV1.appendingPathComponent(agentRel + "/chunks", isDirectory: true),
            updateV2.appendingPathComponent(pagesRel + "/settings", isDirectory: true),
            updateV2.appendingPathComponent(agentRel + "/chunks", isDirectory: true),
        ] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: base) }

        let v1Bytes = Data([0x77, 0x4F, 0x46, 0x32, 0x01, 0x01, 0x01, 0x01])
        let v2Bytes = Data([0x77, 0x4F, 0x46, 0x32, 0x02, 0x02, 0x02, 0x02])
        try Data("<!doctype html>v1".utf8).write(to: updateV1.appendingPathComponent(pagesRel + "/settings/index.html"))
        try Data("<!doctype html>v2".utf8).write(to: updateV2.appendingPathComponent(pagesRel + "/settings/index.html"))
        try Data("var F=\"data:font/woff2;base64,\(v1Bytes.base64EncodedString())\";export{F as default};\n".utf8)
            .write(to: updateV1.appendingPathComponent(agentRel + "/chunks/Inter-latin-wght-V1111111.js"))
        try Data("var F=\"data:font/woff2;base64,\(v2Bytes.base64EncodedString())\";export{F as default};\n".utf8)
            .write(to: updateV2.appendingPathComponent(agentRel + "/chunks/Inter-latin-wght-V2222222.js"))

        let overlay = WebBundleOverlay(bases: [])
        overlay.register(bundled: pagesRoot.deletingLastPathComponent(), output: pagesRel)
        overlay.register(bundled: bundledAgent, output: agentRel)
        overlay.activate(updateV1)

        let servedViews = WebBundleServedViews()
        let handler = PageSchemeHandler(page: .settings, root: pagesRoot, devServer: nil)
        handler.liveOverride = { WebDevOverride() }
        handler.chatFonts.overlay = overlay
        handler.chatFonts.servedViews = servedViews
        handler.chatFonts.bundledAgentPaneRoot = { bundledAgent }

        let pinnedView = WKWebView(frame: .zero)
        let freshView = WKWebView(frame: .zero)
        let docURL = try #require(URL(string: "cmux-page://cmux.settings/"))
        let fontURL = try #require(URL(string: "cmux-page://cmux.settings/chat-font/Inter-latin-wght.woff2"))

        // Load Settings document under v1 so `pinnedView` pins to v1.
        let docReply = try #require(await handler.reply(to: docURL, webView: pinnedView))
        #expect(String(decoding: docReply.body, as: UTF8.self) == "<!doctype html>v1")

        // Activate v2 while `pinnedView` is still open.
        overlay.activate(updateV2)

        // `pinnedView` must keep reading v1's font bytes instead of mixing v2.
        let pinnedFont = try #require(await handler.reply(to: fontURL, webView: pinnedView))
        #expect(pinnedFont.response.statusCode == 200)
        #expect(pinnedFont.response.mimeType == "font/woff2")
        #expect(pinnedFont.body == v1Bytes)

        // A new view opened under v2 must read v2's font bytes (never stale cached v1 bytes).
        let freshFont = try #require(await handler.reply(to: fontURL, webView: freshView))
        #expect(freshFont.response.statusCode == 200)
        #expect(freshFont.response.mimeType == "font/woff2")
        #expect(freshFont.body == v2Bytes)
    }

    @Test func readsChatFontChunkFromIndexedChunksPackArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-font-archive-\(UUID().uuidString)", isDirectory: true)
        let chunks = root.appendingPathComponent("chunks", isDirectory: true)
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fontBytes = Data([0x77, 0x4F, 0x46, 0x32, 0xCA, 0xFE, 0xBA, 0xBE])
        let chunkSource = Data("var G=\"data:font/woff2;base64,\(fontBytes.base64EncodedString())\";export{G as default};\n".utf8)
        let deflated = try (chunkSource as NSData).compressed(using: .zlib) as Data

        let entryName = "Geist-latin-wght-ABCD1234.js"
        let nameData = Data(entryName.utf8)
        var archive = Data("CMUXPK01".utf8)
        func appendLE32(_ v: Int) {
            var le = UInt32(v).littleEndian
            withUnsafeBytes(of: &le) { archive.append(contentsOf: $0) }
        }
        appendLE32(1)
        appendLE32(28)
        appendLE32(nameData.count)
        appendLE32(28 + nameData.count)
        appendLE32(deflated.count)
        archive.append(nameData)
        archive.append(deflated)
        try archive.write(to: chunks.appendingPathComponent(PagePackedFile.archiveName))

        let reader = ChatFontChunkReader(chunksDirectory: chunks)
        #expect(await reader.readFont(named: "Geist-latin-wght.woff2") == fontBytes)
        #expect(await reader.readFont(named: "Missing-latin-wght.woff2") == nil)
    }

    @Test func readsXZChatFontChunksLooseAndFromChunksPackArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-font-xz-\(UUID().uuidString)", isDirectory: true)
        let chunks = root.appendingPathComponent("chunks", isDirectory: true)
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let looseBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x10, 0x20, 0x30, 0x40])
        let looseChunk = Data("var L=\"data:font/woff2;base64,\(looseBytes.base64EncodedString())\";export{L as default};\n".utf8)
        let looseXZ = try (looseChunk as NSData).compressed(using: .lzma) as Data
        try looseXZ.write(to: chunks.appendingPathComponent("Inter-latin-wght-XZ112233.js" + PagePackedFile.xzSuffix))

        let archivedBytes = Data([0x77, 0x4F, 0x46, 0x32, 0xAA, 0xBB, 0xCC, 0xDD])
        let archivedChunk = Data("var A=\"data:font/woff2;base64,\(archivedBytes.base64EncodedString())\";export{A as default};\n".utf8)
        let archivedXZ = try (archivedChunk as NSData).compressed(using: .lzma) as Data
        let entryName = "Geist-latin-wght-XZ445566.js" + PagePackedFile.xzSuffix
        let nameData = Data(entryName.utf8)
        var archive = Data("CMUXPK01".utf8)
        func appendLE32(_ v: Int) {
            var le = UInt32(v).littleEndian
            withUnsafeBytes(of: &le) { archive.append(contentsOf: $0) }
        }
        appendLE32(1)
        appendLE32(28)
        appendLE32(nameData.count)
        appendLE32(28 + nameData.count)
        appendLE32(archivedXZ.count)
        archive.append(nameData)
        archive.append(archivedXZ)
        try archive.write(to: chunks.appendingPathComponent(PagePackedFile.archiveName))

        let reader = ChatFontChunkReader(chunksDirectory: chunks)
        #expect(await reader.readFont(named: "Inter-latin-wght.woff2") == looseBytes)
        #expect(await reader.readFont(named: "Geist-latin-wght.woff2") == archivedBytes)
    }

    @Test func readsChatFontChunkFromSolidV2ChunksPackArchive() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-font-v2-\(UUID().uuidString)", isDirectory: true)
        let chunks = root.appendingPathComponent("chunks", isDirectory: true)
        try FileManager.default.createDirectory(at: chunks, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fontBytes = Data([0x77, 0x4F, 0x46, 0x32, 0x11, 0x22, 0x33, 0x44])
        let chunkSource = Data("var V=\"data:font/woff2;base64,\(fontBytes.base64EncodedString())\";export{V as default};\n".utf8)
        let deflated = try (chunkSource as NSData).compressed(using: .zlib) as Data

        let entryName = "Geist-latin-wght-V2123456.js"
        let nameData = Data(entryName.utf8)
        var archive = Data("CMUXPK02".utf8)
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { archive.append(contentsOf: $0) }
        }
        // 1 entry, 0 solid blocks, header(16) + 1*entry(20) = 36
        appendLE32(1)
        appendLE32(0)
        appendLE32(36)
        appendLE32(UInt32(nameData.count))
        appendLE32(UInt32.max)
        appendLE32(UInt32(36 + nameData.count))
        appendLE32(UInt32(deflated.count))
        archive.append(nameData)
        archive.append(deflated)
        try archive.write(to: chunks.appendingPathComponent(PagePackedFile.archiveName))

        let reader = ChatFontChunkReader(chunksDirectory: chunks)
        #expect(await reader.readFont(named: "Geist-latin-wght.woff2") == fontBytes)
        #expect(await reader.readFont(named: "Missing-latin-wght.woff2") == nil)
    }
}
