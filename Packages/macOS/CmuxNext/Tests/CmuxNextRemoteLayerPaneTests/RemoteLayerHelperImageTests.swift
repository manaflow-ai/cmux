import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import ImageIO
import Testing

/// Images a helper sends (a custom cursor, a snapshot picture) are untrusted bytes: cmux decodes only a PNG within its
/// limits, and only with the PNG decoder. Anything else is the arrow cursor, or no picture.
@MainActor @Suite(.serialized)
struct RemoteLayerHelperImageTests {
    /// An image of `width` x `height` pixels encoded as `type` (a UTI) at `dpi`.
    static func encoded(_ type: String, width: Int, height: Int, dpi: Double = 72) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// A PNG's signature and a header (IHDR) that claims `width` x `height` pixels, and nothing to decode: what a helper
    /// sends to make cmux allocate a huge image.
    static func headerOnlyPNG(width: UInt32, height: UInt32) -> Data {
        func bigEndian(_ value: UInt32) -> [UInt8] { (0..<4).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        let header = bigEndian(13) + Array("IHDR".utf8) + bigEndian(width) + bigEndian(height) + [8, 6, 0, 0, 0] + bigEndian(0)
        return Data(RemoteLayerPNG.signature + header + bigEndian(0) + Array("IEND".utf8) + bigEndian(0xAE42_6082))
    }

    /// The formats ImageIO decodes that are not PNG.
    static let otherFormats = ["public.jpeg", "public.tiff", "com.compuserve.gif"]

    static func cursor(_ png: Data?) -> NSCursor {
        RemoteLayerPaneView.cursor(for: .init(name: RemoteLayerCursorName.custom.rawValue, png: png?.base64EncodedString(), hotX: 3, hotY: 4))
    }

    @Test func aCustomCursorIsAPNGOfAtMost256PointsElseTheArrow() throws {
        // AppKit's cursors exist once there is an application: before it, `NSCursor.arrow` is nil, and a test that ran
        // before any other made a window would compare with nil.
        _ = NSApplication.shared
        // A PNG within the limits is the cursor, at the size it gives in points, a 2x one too.
        let plain = Self.cursor(try Self.encoded("public.png", width: 32, height: 32))
        #expect(plain !== NSCursor.arrow)
        #expect(plain.image.size == NSSize(width: 32, height: 32))
        #expect(plain.hotSpot == NSPoint(x: 3, y: 4))
        let retina = Self.cursor(try Self.encoded("public.png", width: 512, height: 512, dpi: 144))
        #expect(retina !== NSCursor.arrow)
        #expect(retina.image.size == NSSize(width: 256, height: 256))
        // Every other format ImageIO reads: the arrow, never decoded.
        for type in Self.otherFormats {
            #expect(Self.cursor(try Self.encoded(type, width: 32, height: 32)) === NSCursor.arrow, "\(type)")
        }
        // 256 points, but in 2048 pixels (a header past 512 x 512): the arrow, never decoded.
        #expect(Self.cursor(try Self.encoded("public.png", width: 2048, height: 2048, dpi: 576)) === NSCursor.arrow)
        // A header that claims 100,000 x 100,000 pixels; more than 256 points; no image at all; not base64.
        #expect(Self.cursor(Self.headerOnlyPNG(width: 100_000, height: 100_000)) === NSCursor.arrow)
        #expect(Self.cursor(try Self.encoded("public.png", width: 300, height: 300)) === NSCursor.arrow)
        #expect(Self.cursor(Data(RemoteLayerPNG.signature)) === NSCursor.arrow)
        #expect(Self.cursor(nil) === NSCursor.arrow)
        #expect(RemoteLayerPaneView.cursor(for: .init(name: RemoteLayerCursorName.custom.rawValue, png: "not base64")) === NSCursor.arrow)
    }

    @Test func aSnapshotPictureIsAPNGNoLargerThanThePaneElseNone() async throws {
        let (session, helper, window) = try await RemoteLayerPaneSessionTests.running(RemoteLayerPaneSessionTests.StandInLauncher())
        // The first ping answered, so the pane stays running however long the encodes below take.
        let seq = try #require(helper.messages.compactMap(\.inputSequence).max())
        helper.send(.ack(.init(seq: seq)))
        try await RemoteLayerPaneSessionTests.until { session.report["acked_seq"] as? Int == Int(seq) }
        let scale = window.backingScaleFactor
        let pane = (width: Int((480 * scale).rounded(.up)), height: Int((320 * scale).rounded(.up)))
        func requests() -> [UInt64] {
            helper.messages.compactMap { if case .snapshot(let request) = $0 { request.id } else { nil } }
        }
        /// The picture a screenshot gets when the helper answers with `png`.
        func picture(_ png: Data) async throws -> CGImage? {
            let asked = requests().count
            async let answer = session.picture()
            try await RemoteLayerPaneSessionTests.until { requests().count > asked }
            helper.send(.picture(.init(id: try #require(requests().last), png: png.base64EncodedString(), scale: Double(scale))))
            let image = await answer
            // A resize: the next screenshot asks the helper again.
            session.sendGeometry(try #require(session.view.hello()).geometry, sizeChanged: true, fenceSource: nil)
            return image
        }
        // A PNG the pane's size in pixels, or smaller: the picture.
        let whole = try await picture(try Self.encoded("public.png", width: pane.width, height: pane.height))
        #expect(whole?.width == pane.width)
        #expect(whole?.height == pane.height)
        #expect(try await picture(try Self.encoded("public.png", width: 20, height: 10))?.width == 20)
        // Every other format: no picture, never decoded.
        for type in Self.otherFormats {
            #expect(try await picture(try Self.encoded(type, width: 40, height: 30)) == nil, "\(type)")
        }
        // A pixel wider or taller than the pane, or a header that claims far more: no picture, never decoded.
        #expect(try await picture(try Self.encoded("public.png", width: pane.width + 1, height: 10)) == nil)
        #expect(try await picture(try Self.encoded("public.png", width: 10, height: pane.height + 1)) == nil)
        #expect(try await picture(try Self.encoded("public.png", width: 2048, height: 2048)) == nil)
        #expect(try await picture(Self.headerOnlyPNG(width: 100_000, height: 100_000)) == nil)
        #expect(session.phase == .running)
        window.close()
    }

    @Test func aPNGIsCheckedBeforeItIsDecoded() throws {
        let png = try Self.encoded("public.png", width: 40, height: 30)
        let checked = try #require(RemoteLayerPNG(data: png, maxBytes: png.count, maxWidth: 40, maxHeight: 30))
        #expect((checked.width, checked.height) == (40, 30))
        #expect(checked.decode()?.image.width == 40)
        #expect(checked.decode()?.points == CGSize(width: 40, height: 30))
        // Past the byte cap, or the size the caller takes: refused from the header, before any decoder runs.
        #expect(RemoteLayerPNG(data: png, maxBytes: png.count - 1, maxWidth: 40, maxHeight: 30) == nil)
        #expect(RemoteLayerPNG(base64: png.base64EncodedString(), maxBytes: png.count - 3, maxWidth: 40, maxHeight: 30) == nil)
        #expect(RemoteLayerPNG(data: png, maxBytes: png.count, maxWidth: 39, maxHeight: 30) == nil)
        #expect(RemoteLayerPNG(data: png, maxBytes: png.count, maxWidth: 40, maxHeight: 29) == nil)
        // No PNG signature, or no IHDR first, or a zero size.
        for type in Self.otherFormats {
            #expect(RemoteLayerPNG(data: try Self.encoded(type, width: 4, height: 4), maxBytes: 1 << 20, maxWidth: 64, maxHeight: 64) == nil)
        }
        #expect(RemoteLayerPNG(data: Self.headerOnlyPNG(width: 0, height: 4), maxBytes: 1 << 20, maxWidth: 64, maxHeight: 64) == nil)
        var renamed = png
        renamed.replaceSubrange(12..<16, with: Array("IHDX".utf8))
        #expect(RemoteLayerPNG(data: renamed, maxBytes: 1 << 20, maxWidth: 64, maxHeight: 64) == nil)
        // A PNG header whose image ImageIO cannot decode at that size: no image.
        let hollow = try #require(RemoteLayerPNG(data: Self.headerOnlyPNG(width: 8, height: 8), maxBytes: 1 << 20, maxWidth: 64, maxHeight: 64))
        #expect(hollow.decode() == nil)
    }
}
