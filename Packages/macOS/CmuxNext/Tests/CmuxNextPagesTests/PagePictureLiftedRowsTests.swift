import AppKit
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import Foundation
import Testing

/// 2026-12-08: a kept picture of a page stood about a point lower than the live page and a little smaller, so the
/// page moved when the live one arrived (left ink one point down, right ink one point down and one across; read on
/// two films of a cold New Tab key).
///
/// A page in the window's own view tree has no frame band: its web contents fill the page view, which is still
/// lifted one point above the pane's content area. Its capture is the whole view, and it was declared one point
/// shorter: the first row drawn was a row the pane never shows, and pixels against declared points gave the layer a
/// scale a fraction off a whole one. A picture is the rows the pane shows, pixel for point; a page window's capture,
/// which starts under its frame band already, is kept whole.
@MainActor
struct PagePictureLiftedRowsTests {
    private let root: URL
    private let descriptor = PageDescriptor(id: "test.lifted-rows", resource: "lifted-rows", namespaces: [])

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("page-lifted-rows-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))
    }

    private func chromiumView() async throws -> (PageWebView, FakeChromiumPage) {
        let hosting = FakeChromiumHosting()
        let view = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], chromium: hosting))
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        try #require(view.showsChromium, "setup: the page does not show in Chromium")
        return (view, page)
    }

    /// A capture of `width` by `height` pixels as the engine answers it (a PNG, base64): blue, its top `marked` rows red.
    private static func capture(width: Int, height: Int, marked: Int) throws -> String {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: height - marked, width: width, height: marked)) // y runs up: the top rows
        let image = try #require(context.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])).base64EncodedString()
    }

    /// Whether each row of `image`, from the top, is red at its first pixel.
    private static func markedRows(of image: CGImage) throws -> [Bool] {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        // The bitmap's first row in memory is its top row.
        return (0..<image.height).map { row in
            let pixel = data + row * context.bytesPerRow
            return pixel[0] > 150 && pixel[2] < 120
        }
    }

    /// The page fills its view (4 by 5 points, two pixels a point): the capture is the whole view, its first point the
    /// one the view is lifted by. Both pictures a pane keeps (the one with clear areas, and the JPEG one) leave that
    /// point out: 4 by 4 points with the same pixels a point both ways, none of them a lifted row.
    @Test func aPictureOfAPageThatFillsItsViewLeavesOutThePointItIsLiftedBy() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (view, page) = try await chromiumView()
        defer { view.close() }
        view.frame = NSRect(x: 0, y: 0, width: 4, height: 5)
        let whole = try Self.capture(width: 8, height: 10, marked: 2)
        page.answer = { method, _ in method == "Page.captureScreenshot" ? #"{"data":"\#(whole)"}"# : nil }

        let clear = try #require(await view.clearAreaSnapshot(), "the page gave no picture with its clear areas")
        let plain = try #require(await view.snapshot(), "the page gave no picture")
        for (name, picture) in [("clear areas", clear), ("plain", plain)] {
            let pixels = try #require(picture.cgImage(forProposedRect: nil, context: nil, hints: nil), "\(name): the picture has no pixels")
            #expect(picture.size == NSSize(width: 4, height: 4), "\(name): declared at \(picture.size)")
            // The same pixels a point both ways: a layer reads its scale from them, and draws at it.
            let across = CGFloat(pixels.width) / picture.size.width, down = CGFloat(pixels.height) / picture.size.height
            #expect(across == down, "\(name): \(across) pixels a point across and \(down) down (\(pixels.width) by \(pixels.height) pixels)")
            let rows = try Self.markedRows(of: pixels)
            #expect(!rows.isEmpty && !rows.contains(true), "\(name): the picture starts with rows the pane never shows: \(rows)")
        }
    }

    /// A page window lays its web contents under its frame band, so its capture is the content area already (4 by 4
    /// points for a view of 4 by 5): no row of it goes, and its first rows stay its first.
    @Test func aPictureOfAPageWindowIsItsWholeCapture() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (view, page) = try await chromiumView()
        defer { view.close() }
        view.frame = NSRect(x: 0, y: 0, width: 4, height: 5)
        let contents = try Self.capture(width: 8, height: 8, marked: 2)
        page.answer = { method, _ in method == "Page.captureScreenshot" ? #"{"data":"\#(contents)"}"# : nil }

        let picture = try #require(await view.clearAreaSnapshot(), "the page gave no picture")
        let pixels = try #require(picture.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(picture.size == NSSize(width: 4, height: 4))
        let across = CGFloat(pixels.width) / picture.size.width, down = CGFloat(pixels.height) / picture.size.height
        #expect(across == down, "\(across) pixels a point across and \(down) down (\(pixels.width) by \(pixels.height) pixels)")
        // Its first point (a quarter of its rows) is still the page's own first point.
        let rows = try Self.markedRows(of: pixels)
        #expect(rows.first == true && rows.last == false && rows.filter { $0 }.count * 4 == rows.count, "rows of the page's own top went: \(rows)")
    }

    /// Which captures hold lifted rows, by their pixels against the view's points: one as tall as the view does (at
    /// any whole scale, and in a view half a point larger than its page), one a band shorter does not.
    @Test func aCaptureAsTallAsItsViewHoldsTheLiftedRows() {
        let view = CGSize(width: 875, height: 650), half = CGSize(width: 875.5, height: 650.5)
        #expect(PageWebView.liftedRows(pixels: CGSize(width: 875, height: 650), view: view, band: 1) == 1)
        #expect(PageWebView.liftedRows(pixels: CGSize(width: 1750, height: 1300), view: view, band: 1) == 2)
        #expect(PageWebView.liftedRows(pixels: CGSize(width: 1750, height: 1300), view: half, band: 1) == 2)
        #expect(PageWebView.liftedRows(pixels: CGSize(width: 875, height: 649), view: view, band: 1) == 0)
        #expect(PageWebView.liftedRows(pixels: CGSize(width: 1750, height: 1298), view: view, band: 1) == 0)
        #expect(PageWebView.liftedRows(pixels: CGSize(width: 1751, height: 1299), view: half, band: 1) == 0)
        // Nothing to read: no pixels, a view with no size, no band.
        #expect(PageWebView.liftedRows(pixels: .zero, view: view, band: 1) == 0)
        #expect(PageWebView.liftedRows(pixels: CGSize(width: 875, height: 650), view: .zero, band: 1) == 0)
        #expect(PageWebView.liftedRows(pixels: CGSize(width: 875, height: 650), view: view, band: 0) == 0)
    }
}
