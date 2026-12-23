#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import ImageIO
import Testing
import UniformTypeIdentifiers

/// A reply's pictures as the page draws them (Markdown.tsx `Thumbs`, chips.css `.cv-thumb`). aed5b5f1 drew each as its name.
@MainActor @Suite("Pictures in a reply")
struct ReplyPictureTests {
    static func reply(_ json: String) throws -> TranscriptItem {
        let page = try JSONDecoder().decode(PageReply.self, from: Data(json.utf8))
        return TranscriptItem(id: "a", role: .assistant, kind: .text, rich: page.rich)
    }

    static func view(_ json: String, width: CGFloat = 700) throws -> MetalTranscriptNSView {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        view.setFrameSize(NSSize(width: width, height: 600))
        view.setItems([try reply(json)])
        _ = view.surface.viewport.frame()
        return view
    }

    static func picture(_ width: Int, _ height: Int) throws -> TranscriptPixels {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        return try #require(TranscriptPixels(image))
    }

    static func placed(_ view: MetalTranscriptNSView) -> [PlacedPicture] {
        view.surface.viewport.frame().blocks.flatMap(\.block.pictures)
    }

    /// A picture is asked for once as it nears the screen, waits in a frame of 16 by 10, then takes its own shape.
    @Test func aPictureTakesItsOwnShapeOnceItLoads() throws {
        let view = try #require(MetalTranscriptNSView(presenter: MacAgentPanePresenter()))
        var asked: [String] = []
        view.surface.onPicture = { asked.append($0) }
        view.setFrameSize(NSSize(width: 700, height: 600))
        view.setItems([try Self.reply(#"[{"b":"p","i":"The bed:"},{"b":"i","items":[{"src":"bed.png","alt":"A bed"}]},{"b":"p","i":"It is dry."}]"#)])
        for _ in 0..<3 { _ = view.surface.viewport.frame() }
        #expect(asked == ["bed.png"])
        let waiting = try #require(Self.placed(view).first)
        #expect(!waiting.sized && waiting.frame.size == CGSize(width: 480, height: 300))
        // A phone's shot: 360 tall at most, a column as narrow as that makes it.
        view.surface.setPicture(try Self.picture(39, 84), size: CGSize(width: 390, height: 840), for: "bed.png")
        let shown = try #require(Self.placed(view).first)
        #expect(shown.sized && shown.frame.height == 360 && abs(shown.frame.width - 167.142) < 0.01)
        #expect(shown.frame.minX == waiting.frame.minX && shown.frame.minY == waiting.frame.minY)
        #expect(view.surface.document.totalHeight > 0 && asked == ["bed.png"])
    }

    /// A small picture is never blown up; a wide one is as wide as the column.
    @Test(arguments: [(CGSize(width: 120, height: 60), 120.0), (CGSize(width: 2000, height: 100), 0.0)])
    func aPictureIsNoLargerThanItIs(size: CGSize, width: Double) throws {
        let view = try Self.view(#"[{"b":"i","items":[{"src":"bed.png","alt":""}]}]"#)
        let column = MacAgentPanePresenter().column(view.surface.document.context.width)
        view.surface.setPicture(try Self.picture(20, 10), size: size, for: "bed.png")
        let shown = try #require(Self.placed(view).first)
        let expected = width > 0 ? CGFloat(width) : column.right - column.left
        #expect(abs(shown.frame.width - expected) < 0.01 && abs(shown.frame.height - expected * size.height / size.width) < 0.01)
    }

    /// A pair sits side by side, each centred in its share over its caption.
    @Test func aPairSitsSideBySideOverItsCaptions() throws {
        let view = try Self.view(#"[{"b":"i","items":[{"src":"a.png","alt":"","cap":"Before","w":100,"h":50},{"src":"b.png","alt":"","cap":"After","w":100,"h":80}]}]"#)
        let pictures = Self.placed(view), block = try #require(view.surface.viewport.frame().blocks.first?.block)
        #expect(pictures.count == 2 && pictures[0].frame.minY == pictures[1].frame.minY && pictures[0].frame.maxX < pictures[1].frame.minX)
        #expect(block.text == "Before\nAfter" && block.lines.count == 2)
        for (picture, line) in zip(pictures, block.lines) {
            let words = CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil))
            #expect(abs(picture.frame.midX - (line.origin.x + words / 2)) < 0.6 && abs(line.top - picture.frame.maxY - 4) < 0.01)
        }
        view.surface.selectAll()
        #expect(view.surface.selectedText?.contains("After") == true)
    }

    /// A picture that loads over the reader's place does not move what they read.
    @Test func aPictureThatLoadsAboveKeepsTheReadersPlace() throws {
        let prose = (0..<60).map { #"{"b":"p","i":"Row \#($0) of the garden, dug and watered."}"# }.joined(separator: ",")
        let view = try Self.view(#"[{"b":"i","items":[{"src":"bed.png","alt":""}]},"# + prose + "]"), viewport = view.surface.viewport
        viewport.setOffset(500, byReader: true)
        let before = try #require(viewport.frame().blocks.first { $0.y >= 0 })
        view.surface.setPicture(try Self.picture(10, 10), size: CGSize(width: 100, height: 100), for: "bed.png")
        viewport.setOffset(viewport.offset - 480, byReader: true)
        _ = viewport.frame()
        viewport.setOffset(viewport.offset + 480, byReader: true)
        let after = try #require(viewport.frame().blocks.first { $0.index == before.index })
        #expect(abs(after.y - before.y) < 1)
    }

    /// A picture keeps its colours, on every screen. ImageIO's thumbnails have alpha first in memory, and 65217beb read them as
    /// blue first: a green leaf (#4CA05A) drew pink. And its layer said no colour space, so a wide-gamut screen drew every
    /// colour stronger than the page's.
    @Test func aPictureKeepsItsColours() throws {
        let context = try #require(CGContext(data: nil, width: 64, height: 40, bitsPerComponent: 8, bytesPerRow: 0, space: TranscriptPixels.space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(try #require(CGColor(colorSpace: TranscriptPixels.space, components: [76 / 255, 160 / 255, 90 / 255, 1])))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 40))
        let file = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(file, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(writer))
        let source = try #require(CGImageSourceCreateWithData(file, nil))
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true] as CFDictionary
        let thumbnail = try #require(CGImageSourceCreateThumbnailAtIndex(source, 0, options))

        let view = try Self.view(#"[{"b":"i","items":[{"src":"leaf.png","alt":""}]}]"#)
        view.surface.setPicture(TranscriptPixels(thumbnail), size: CGSize(width: 64, height: 40), for: "leaf.png")
        let texture = try #require(view.surface.renderer.pictures["leaf.png"])
        var pixel = [UInt8](repeating: 0, count: 4)
        texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(30, 20, 1, 1), mipmapLevel: 0)
        #expect(texture.pixelFormat == .bgra8Unorm && pixel == [90, 160, 76, 255])
        let layer = try #require(view.layer as? CAMetalLayer)
        #expect(layer.colorspace?.name == CGColorSpace.sRGB)
    }

    /// One that will not show says so, and its button sends the page's own action.
    @Test func aPictureThatWillNotShowOffersOpen() throws {
        let view = try Self.view(#"[{"b":"i","items":[{"src":"/x/bed.png","alt":"A bed","as":"card","name":"bed.png","press":"path:0:/x/bed.png"}]}]"#)
        let block = try #require(view.surface.viewport.frame().blocks.first?.block)
        #expect(block.pictures.isEmpty && block.controls.map(\.action) == ["press:path:0:/x/bed.png"] && !block.glyphs.isEmpty)
    }
}
#endif
