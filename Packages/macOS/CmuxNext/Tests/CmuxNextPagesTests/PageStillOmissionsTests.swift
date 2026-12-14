import AppKit
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import Foundation
import Testing

/// Leo, 2026-12-13: "the placeholder scroll rail is kinda bad sometimes because it causes doubling ups.. maybe we
/// should justnot have the scrol rail skeleton placeholder drawn". A picture the app drew in a chat's place held the rail as it was when the
/// picture was taken, and the live rail drew beside it: two columns of ticks, offset. Every picture of a page now
/// leaves the rail's strip clear, so only the live rail draws (``PageStillOmissions``).
@MainActor
struct PageStillOmissionsTests {
    private let root: URL
    private let descriptor = PageDescriptor(id: "test.still-omissions", resource: "still-omissions", namespaces: [])

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("page-still-omissions-\(UUID().uuidString)", isDirectory: true)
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

    /// An opaque blue picture of `width` by `height` pixels.
    private static func blue(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    /// Each pixel's alpha, by row from the top.
    private static func alphas(of image: CGImage) throws -> [[UInt8]] {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        // The bitmap's first row in memory is its top row.
        return (0..<image.height).map { row in (0..<image.width).map { data[row * context.bytesPerRow + $0 * 4 + 3] } }
    }

    @Test func aPageAnswerGivesBoxesInsideThePicture() {
        #expect(PageStillOmissions.boxes([0.75, 0, 0.25, 1] as [Any]) == [CGRect(x: 0.75, y: 0, width: 0.25, height: 1)])
        // A part's margin can reach past the viewport's edge: the box stops at it.
        #expect(PageStillOmissions.boxes([0.75, -0.25, 0.5, 0.75] as [Any]) == [CGRect(x: 0.75, y: 0, width: 0.25, height: 0.5)])
        // Two parts (the live rail and a drawn copy's), each its own box.
        #expect(PageStillOmissions.boxes([0, 0, 0.1, 1, 0.9, 0, 0.1, 1] as [Any]).count == 2)
        // No parts, an answer of another shape, or a box wholly outside: nothing to clear.
        #expect(PageStillOmissions.boxes(nil).isEmpty)
        #expect(PageStillOmissions.boxes([0.1, 0.2, 0.3] as [Any]).isEmpty)
        #expect(PageStillOmissions.boxes(["a", 0, 1, 1] as [Any]).isEmpty)
        #expect(PageStillOmissions.boxes([1.5, 0, 0.25, 1] as [Any]).isEmpty)
    }

    @Test func aClearedBoxLeavesItsPixelsClearAndTheRestAsTheyWere() throws {
        let image = try Self.blue(width: 20, height: 10)
        let cleared = PageStillOmissions.cleared([CGRect(x: 0.75, y: 0, width: 0.25, height: 1)], in: image)
        let rows = try Self.alphas(of: cleared)
        for row in rows {
            #expect(row[..<15].allSatisfy { $0 == 255 }, "a pixel left of the rail's strip went: \(row)")
            #expect(row[15...].allSatisfy { $0 == 0 }, "a pixel of the rail's strip stayed: \(row)")
        }
        // Nothing to clear: the picture itself.
        #expect(PageStillOmissions.cleared([], in: image) === image)
    }

    /// A Chromium page whose rail is its right quarter: its picture holds no rail pixel, and the rest of the page.
    @Test func aPictureOfAPageLeavesItsRailOut() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (view, page) = try await chromiumView()
        defer { view.close() }
        view.frame = NSRect(x: 0, y: 0, width: 8, height: 4)
        let png = try #require(NSBitmapImageRep(cgImage: try Self.blue(width: 16, height: 8)).representation(using: .png, properties: [:]))
            .base64EncodedString()
        page.answer = { method, params in
            if method == "Page.captureScreenshot" { return #"{"data":"\#(png)"}"# }
            if method == "Runtime.evaluate", (params["expression"] as? String)?.contains("acpmux-minimap__rail") == true {
                return #"{"result":{"value":[0.75,0,0.25,1]}}"#
            }
            return nil
        }
        for (name, picture) in [("plain", await view.snapshot()), ("clear areas", await view.clearAreaSnapshot())] {
            let image = try #require(picture?.cgImage(forProposedRect: nil, context: nil, hints: nil), "\(name): no picture")
            for row in try Self.alphas(of: image) {
                #expect(row[..<(image.width * 3 / 4)].allSatisfy { $0 == 255 }, "\(name): the page left of its rail went: \(row)")
                #expect(row[(image.width * 3 / 4)...].allSatisfy { $0 == 0 }, "\(name): the rail's strip drew: \(row)")
            }
        }
        let card = try #require(await view.picture(maxPixelWidth: 16), "card: no picture")
        let cardRows = try Self.alphas(of: card)
        #expect(cardRows.allSatisfy { $0[(card.width * 3 / 4)...].allSatisfy { $0 == 0 } }, "card: the rail's strip drew")
    }

    /// A page with no rail answers nothing: its picture is the whole page.
    @Test func aPictureOfAPageWithNoRailIsWhole() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (view, page) = try await chromiumView()
        defer { view.close() }
        view.frame = NSRect(x: 0, y: 0, width: 8, height: 4)
        let png = try #require(NSBitmapImageRep(cgImage: try Self.blue(width: 16, height: 8)).representation(using: .png, properties: [:]))
            .base64EncodedString()
        page.answer = { method, _ in method == "Page.captureScreenshot" ? #"{"data":"\#(png)"}"# : nil }
        let image = try #require(await view.snapshot()?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(try Self.alphas(of: image).allSatisfy { $0.allSatisfy { $0 == 255 } }, "a page with no rail lost pixels")
    }
}
