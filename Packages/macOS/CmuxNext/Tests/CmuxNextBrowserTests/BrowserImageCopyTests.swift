import AppKit
import Foundation
import os
import Testing
@testable import CmuxNextBrowser

/// Copy Image (`browser.image.copy`): loading `file://`, `data:`, `http(s)://`, `blob:`, and SVG
/// images and replacing the pasteboard with valid PNG + TIFF image data.
@Suite @MainActor
struct BrowserImageCopyTests {
    // MARK: Fixtures

    private static func makeBitmap(width: Int, height: Int, color: NSColor) throws -> NSBitmapImageRep {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        color.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private static func makePNG(width: Int, height: Int, color: NSColor = .systemOrange) throws -> Data {
        let rep = try makeBitmap(width: width, height: height, color: color)
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    private static func makeJPEG(width: Int, height: Int, color: NSColor = .systemBlue) throws -> Data {
        let rep = try makeBitmap(width: width, height: height, color: color)
        return try #require(rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]))
    }

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-browser-image-copy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func pixelSize(of image: NSImage) -> (Int, Int)? {
        if let rep = image.representations.compactMap({ $0 as? NSBitmapImageRep }).first {
            return (rep.pixelsWide, rep.pixelsHigh)
        }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return (cg.width, cg.height)
    }

    private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    // MARK: file:// images

    @Test func fileURLPNGAndJPEGRoundTrip() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pngBytes = try Self.makePNG(width: 24, height: 18, color: .systemRed)
        let pngURL = dir.appendingPathComponent("rust-gear.png")
        try pngBytes.write(to: pngURL)

        let jpegBytes = try Self.makeJPEG(width: 30, height: 20, color: .systemGreen)
        let jpegURL = dir.appendingPathComponent("photo.jpg")
        try jpegBytes.write(to: jpegURL)

        let tab = MockBrowserTab()
        let loadedPNG = try #require(await BrowserImageData.loadImage(pngURL, page: tab))
        #expect(Self.pixelSize(of: loadedPNG) == (24, 18))

        let loadedJPEG = try #require(await BrowserImageData.loadImage(jpegURL, page: tab))
        #expect(Self.pixelSize(of: loadedJPEG) == (30, 20))
        // Direct file:// raster images never need a page JS round-trip.
        #expect(tab.commands.isEmpty)
    }

    @Test func fileURLWithSpacesQueryFragmentAndSymlink() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pngBytes = try Self.makePNG(width: 16, height: 12)
        let spacedURL = dir.appendingPathComponent("rust gear icon.png")
        try pngBytes.write(to: spacedURL)

        let withQuery = try #require(URL(string: "\(spacedURL.absoluteString)?v=2#preview"))
        let fromQuery = try #require(await BrowserImageData.loadImage(withQuery))
        #expect(Self.pixelSize(of: fromQuery) == (16, 12))

        let linkURL = dir.appendingPathComponent("alias.png")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: spacedURL)
        let fromLink = try #require(await BrowserImageData.loadImage(linkURL))
        #expect(Self.pixelSize(of: fromLink) == (16, 12))
    }

    @Test func fileURLRejectsMissingDirectoryAndRemoteHost() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        await #expect(throws: (any Error).self) { _ = try await BrowserImageData.load(dir) }
        let missing = dir.appendingPathComponent("missing.png")
        await #expect(throws: (any Error).self) { _ = try await BrowserImageData.load(missing) }

        let remoteFile = try #require(URL(string: "file://other-host.local/tmp/icon.png"))
        await #expect(throws: URLError.self) { _ = try await BrowserImageData.load(remoteFile) }
    }

    // MARK: data: URIs

    @Test func dataURIPNGJPEGAndUnpaddedBase64() async throws {
        let pngBytes = try Self.makePNG(width: 14, height: 10)
        let base64 = pngBytes.base64EncodedString()
        let dataURL = try #require(URL(string: "data:image/png;base64,\(base64)"))
        let tab = MockBrowserTab()

        let pngImage = try #require(await BrowserImageData.loadImage(dataURL, page: tab))
        #expect(Self.pixelSize(of: pngImage) == (14, 10))
        #expect(tab.commands.isEmpty)

        // Unpadded base64 with whitespace.
        let unpadded = base64.replacingOccurrences(of: "=", with: "")
        let unpaddedURL = try #require(URL(string: "data:image/png;charset=utf-8;base64,\(unpadded)"))
        let unpaddedImage = try #require(await BrowserImageData.loadImage(unpaddedURL))
        #expect(Self.pixelSize(of: unpaddedImage) == (14, 10))

        let jpegBytes = try Self.makeJPEG(width: 22, height: 16)
        let jpegURL = try #require(URL(string: "data:image/jpeg;base64,\(jpegBytes.base64EncodedString())"))
        let jpegImage = try #require(await BrowserImageData.loadImage(jpegURL))
        #expect(Self.pixelSize(of: jpegImage) == (22, 16))
    }

    @Test func dataURIMalformedThrows() async throws {
        let noComma = try #require(URL(string: "data:image/png;base64"))
        await #expect(throws: URLError.self) { _ = try await BrowserImageData.load(noComma) }
    }

    // MARK: Remote http(s):// images & authenticated fallback

    @Test func remoteHTTPImageLoadsAndFallsBackToPageWhenUnauthenticatedFails() async throws {
        let pngBytes = try Self.makePNG(width: 28, height: 14)
        let okURL = try #require(URL(string: "https://images.example.test/rust-gear.png"))
        let authURL = try #require(URL(string: "https://private.example.test/secret.png"))
        let htmlURL = try #require(URL(string: "https://private.example.test/login-redirect.png"))

        StubURLProtocol.register(url: okURL, statusCode: 200, data: pngBytes)
        StubURLProtocol.register(url: authURL, statusCode: 401, data: Data("unauthorized".utf8))
        StubURLProtocol.register(url: htmlURL, statusCode: 200, data: Data("<html>login</html>".utf8))
        defer {
            StubURLProtocol.unregister(url: okURL)
            StubURLProtocol.unregister(url: authURL)
            StubURLProtocol.unregister(url: htmlURL)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)

        let tab = MockBrowserTab()
        let direct = try #require(await BrowserImageData.loadImage(okURL, page: tab, session: session))
        #expect(Self.pixelSize(of: direct) == (28, 14))
        #expect(tab.commands.isEmpty)

        // Direct load rejects 401.
        await #expect(throws: URLError.self) { _ = try await BrowserImageData.load(authURL, session: session) }

        // With a live page, 401 and HTML login redirect fall back to page extraction.
        let fallbackPNG = try Self.makePNG(width: 20, height: 20, color: .systemPurple)
        tab.evaluationResult = .string("data:image/png;base64,\(fallbackPNG.base64EncodedString())")

        let fromAuth = try #require(await BrowserImageData.loadImage(authURL, page: tab, session: session))
        #expect(Self.pixelSize(of: fromAuth) == (20, 20))
        #expect(tab.commands.count == 1)

        let fromHTML = try #require(await BrowserImageData.loadImage(htmlURL, page: tab, session: session))
        #expect(Self.pixelSize(of: fromHTML) == (20, 20))
        #expect(tab.commands.count == 2)
    }

    // MARK: blob: and SVG images via live page

    @Test func blobURLAndFileSVGFallBackToPageExtraction() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let rasterized = try Self.makePNG(width: 32, height: 32, color: .systemOrange)
        let tab = MockBrowserTab()
        tab.evaluationResult = .string("data:image/png;base64,\(rasterized.base64EncodedString())")

        let blobURL = try #require(URL(string: "blob:https://example.test/550e8400-e29b-41d4-a716-446655440000"))
        await #expect(throws: URLError.self) { _ = try await BrowserImageData.load(blobURL) }
        let blobImage = try #require(await BrowserImageData.loadImage(blobURL, page: tab))
        #expect(Self.pixelSize(of: blobImage) == (32, 32))
        guard case .evaluate(let blobScript)? = tab.commands.last else {
            Issue.record("expected page evaluate for blob: URL")
            return
        }
        #expect(blobScript.contains(blobURL.absoluteString))

        // Local file:// SVG passes an untainted base64 data:image/svg+xml URI to the page canvas.
        let svgContent = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"32\" height=\"32\"><circle cx=\"16\" cy=\"16\" r=\"12\"/></svg>"
        let svgURL = dir.appendingPathComponent("rust-gear.svg")
        try Data(svgContent.utf8).write(to: svgURL)

        let svgImage = try #require(await BrowserImageData.loadImage(svgURL, page: tab))
        #expect(Self.pixelSize(of: svgImage) == (32, 32))
        guard case .evaluate(let svgScript)? = tab.commands.last else {
            Issue.record("expected page evaluate for file:// SVG")
            return
        }
        #expect(svgScript.contains("data:image/svg+xml;base64,"))
    }

    // MARK: Pasteboard item & replacement

    @Test func imagePasteboardItemCarriesValidPNGAndTIFFWithoutLeakingFileURL() throws {
        let pngBytes = try Self.makePNG(width: 26, height: 19, color: .systemOrange)
        let image = try #require(NSImage(data: pngBytes))

        let fileSource = URL(fileURLWithPath: "/tmp/rust-gear.png")
        let fileItem = try #require(NSPasteboard.imagePasteboardItem(image, source: fileSource))
        let png = try #require(fileItem.data(forType: .png))
        let tiff = try #require(fileItem.data(forType: .tiff))
        #expect(png.starts(with: Self.pngSignature))
        #expect(Self.pixelSize(of: try #require(NSImage(data: png))) == (26, 19))
        #expect(Self.pixelSize(of: try #require(NSImage(data: tiff))) == (26, 19))
        #expect(fileItem.string(forType: .URL) == nil)
        #expect(fileItem.string(forType: .fileURL) == nil)
        #expect(fileItem.string(forType: .string) == nil)

        // JPEG image also produces both PNG and TIFF.
        let jpegImage = try #require(NSImage(data: try Self.makeJPEG(width: 18, height: 12)))
        let dataSource = try #require(URL(string: "data:image/jpeg;base64,abc"))
        let dataItem = try #require(NSPasteboard.imagePasteboardItem(jpegImage, source: dataSource))
        #expect(try #require(dataItem.data(forType: .png)).starts(with: Self.pngSignature))
        #expect(dataItem.data(forType: .tiff) != nil)
        #expect(dataItem.string(forType: .URL) == nil)

        // Web http(s) source keeps .URL on the same item, never .fileURL or .string.
        let webSource = try #require(URL(string: "https://example.com/rust-gear.png"))
        let webItem = try #require(NSPasteboard.imagePasteboardItem(image, source: webSource))
        #expect(webItem.data(forType: .png) != nil)
        #expect(webItem.data(forType: .tiff) != nil)
        #expect(webItem.string(forType: .URL) == webSource.absoluteString)
        #expect(webItem.string(forType: .string) == nil)
    }

    nonisolated private static let hasPasteboard: Bool = {
        let board = NSPasteboard(name: NSPasteboard.Name("cmux-browser-image-probe-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        return board.setString("probe", forType: .string) && board.string(forType: .string) == "probe"
    }()

    @Test(.enabled(if: hasPasteboard, "needs a pasteboard server"))
    func writeImageClearsPreviousClipboardAndWritesValidPNGAndTIFF() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let oldImage = try #require(NSImage(data: try Self.makePNG(width: 8, height: 8, color: .systemGray)))
        let newFile = dir.appendingPathComponent("rust-gear.png")
        try Self.makePNG(width: 40, height: 32, color: .systemOrange).write(to: newFile)

        let board = NSPasteboard(name: NSPasteboard.Name("cmux-browser-image-copy-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        // Seed previous clipboard content (old screenshot + text).
        board.clearContents()
        board.writeObjects([oldImage])
        board.setString("stale clipboard text", forType: .string)
        let beforeCount = board.changeCount

        let loaded = try #require(await BrowserImageData.loadImage(newFile))
        board.writeImage(loaded, source: newFile)

        #expect(board.changeCount > beforeCount)
        #expect(board.pasteboardItems?.count == 1)
        #expect(board.string(forType: .string) == nil)
        #expect(board.string(forType: .fileURL) == nil)

        let png = try #require(board.data(forType: .png))
        let tiff = try #require(board.data(forType: .tiff))
        #expect(png.starts(with: Self.pngSignature))
        #expect(Self.pixelSize(of: try #require(NSImage(data: png))) == (40, 32))
        #expect(Self.pixelSize(of: try #require(NSImage(data: tiff))) == (40, 32))
    }
}

/// Minimal in-process URLProtocol stub for deterministic http(s) tests.
private nonisolated final class StubURLProtocol: URLProtocol {
    private struct Stub: Sendable {
        let statusCode: Int
        let data: Data
    }

    private static let stubs = OSAllocatedUnfairLock<[URL: Stub]>(initialState: [:])

    static func register(url: URL, statusCode: Int, data: Data) {
        stubs.withLock { $0[url] = Stub(statusCode: statusCode, data: data) }
    }

    static func unregister(url: URL) {
        stubs.withLock { _ = $0.removeValue(forKey: url) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        return stubs.withLock { $0[url] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let stub = Self.stubs.withLock({ $0[url] }),
              let response = HTTPURLResponse(url: url, statusCode: stub.statusCode, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
