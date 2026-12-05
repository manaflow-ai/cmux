import AppKit
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The user, 2026-10-21: "in chief i need to be able to right click any image/video etc 'copy'".
/// A right-click on an image in an agent chat (Chromium or WebKit page) offers Open Image, Copy
/// Image, Save Image As…, Quick Look and Show in Finder. The page sends the image it shows (a
/// `data:` URL) and the host keeps a named copy: Copy puts that file and the image's bytes on the
/// pasteboard, Save As… offers it under the image's own name, Quick Look previews it. Each spends
/// the person's click. Copy's item is recorded, not written: the CI Macs' pasteboard server answers
/// inconsistently (HomePasteAnywhereTests), and the user's clipboard is never touched.
@MainActor @Suite(.serialized)
struct AgentPaneImageMenuActionsTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A real 2×2 PNG.
    private static let png: Data = {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }()
    private static let pngSource = "data:image/png;base64," + png.base64EncodedString()

    private static func ask(_ model: AgentPaneModel, _ method: String, _ params: [String: Any], click: Bool = true) async -> [String: Any] {
        if click { model.transport.gestures.record(click: true) }
        return await model.respond(to: AgentPaneRequest(body: ["method": method, "params": params]))
    }

    private static func errorCode(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    private static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("image-menu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private final class Effects {
        var saved: [(URL, String)] = []
        var looked: [URL] = []
        var copied: [NSPasteboardItem] = []
    }

    private static func model(_ folder: URL) -> (AgentPaneModel, Effects) {
        let model = AgentPaneModel(host: NoHost())
        let effects = Effects()
        model.replyLinks.imageFolder = folder.appendingPathComponent("copies", isDirectory: true)
        model.replyLinks.copyItem = { effects.copied.append($0); return true }
        model.replyLinks.saveFile = { effects.saved.append(($0, $1)) }
        model.replyLinks.quickLookFile = { effects.looked.append($0) }
        return (model, effects)
    }

    @Test func copyImagePutsTheFileAndItsBytesOnThePasteboard() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, effects) = Self.model(folder)

        let reply = await Self.ask(model, "image.copy", ["src": Self.pngSource, "name": "chart.png"])
        #expect(Self.errorCode(reply) == nil, "\(reply)")
        let item = try #require(effects.copied.first)
        let file = try #require(item.string(forType: .fileURL).flatMap(URL.init(string:)))
        #expect(file.isFileURL)
        #expect(file.pathExtension == "png")
        #expect(try Data(contentsOf: file) == Self.png)
        #expect(item.data(forType: .png) == Self.png)
        // Apps that read only TIFF get the picture too: offered now, made when a reader asks, so the
        // Copy holds the main thread for no decode (ask-80aba21356).
        #expect(item.types.contains(.tiff))
        #expect(AgentPaneLazyTIFF(source: Self.png).tiff().flatMap(NSImage.init(data:)) != nil)
        #expect(AgentPaneLazyTIFF(source: Data("not a picture".utf8)).tiff() == nil)

        // No click, no copy.
        let unclicked = await Self.ask(model, "image.copy", ["src": Self.pngSource, "name": "chart.png"], click: false)
        #expect(Self.errorCode(unclicked) == AgentPaneReplyError.gestureRequired.rawValue)
        #expect(effects.copied.count == 1)
    }

    /// A JPEG copies as PNG too, so an app that reads only PNG (or a pasted composer) gets it.
    @Test func copyImageOfAJPEGAlsoPutsPNGOnThePasteboard() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, effects) = Self.model(folder)
        let jpeg = try #require(NSBitmapImageRep(data: Self.png)?.representation(using: .jpeg, properties: [:]))

        let reply = await Self.ask(model, "image.copy", ["src": "data:image/jpeg;base64," + jpeg.base64EncodedString(), "name": "photo"])
        #expect(Self.errorCode(reply) == nil, "\(reply)")
        let item = try #require(effects.copied.first)
        #expect(item.string(forType: .fileURL).flatMap(URL.init(string:))?.pathExtension == "jpg")
        #expect(item.data(forType: NSPasteboard.PasteboardType("public.jpeg")) == jpeg)
        // PNG and TIFF are offered now and made when a reader asks (ask-80aba21356).
        #expect(item.types.contains(.png))
        #expect(item.types.contains(.tiff))
        #expect(AgentPaneLazyTIFF(source: jpeg).png().flatMap(NSImage.init(data:)) != nil)
        #expect(AgentPaneLazyTIFF(source: jpeg).tiff().flatMap(NSImage.init(data:)) != nil)
    }

    @Test func saveImageAsOffersTheCopyUnderTheImagesOwnName() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, effects) = Self.model(folder)

        let reply = await Self.ask(model, "image.save", ["src": Self.pngSource, "name": "build log"])
        #expect(Self.errorCode(reply) == nil, "\(reply)")
        let (file, name) = try #require(effects.saved.first)
        #expect(try Data(contentsOf: file) == Self.png)
        #expect(name == "build log.png")
    }

    @Test func quickLookPreviewsTheCopy() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, effects) = Self.model(folder)

        let reply = await Self.ask(model, "image.quickLook", ["src": Self.pngSource, "name": "chart"])
        #expect(Self.errorCode(reply) == nil, "\(reply)")
        let file = try #require(effects.looked.first)
        #expect(try Data(contentsOf: file) == Self.png)

        let text = await Self.ask(model, "image.quickLook", ["src": "data:text/html;base64,PGgxPg==", "name": "x"])
        #expect(Self.errorCode(text) != nil)
        #expect(effects.looked.count == 1)
    }

    @Test func theImageMenuOffersCopySaveQuickLookAndShowInFinder() {
        var ran: [String] = []
        let menu = NSMenu()
        AgentPaneContextMenu.rebuild(menu, target: AgentPaneMessageTarget(text: "", opensImage: true), devTools: false,
                                     actions: .init(copy: { _ in }, fork: { _ in }, page: { name, _ in ran.append(name) }))
        let titles = menu.items.map(\.title)
        // Copy leads (Leo, 2026-11-27: "i need to be able to copy images that i pasted").
        #expect(Array(titles.prefix(5)) == [AgentPaneMenuStrings.copyImage, AgentPaneMenuStrings.openImage,
                                            AgentPaneMenuStrings.saveImageAs, AgentPaneMenuStrings.quickLook,
                                            AgentPaneMenuStrings.showInFinder])
        for item in menu.items.prefix(5) {
            _ = (item.target as? NSObject)?.perform(item.action, with: item)
        }
        #expect(ran == ["chat.menu.copyImage", "chat.menu.openImage", "chat.menu.saveImage", "chat.menu.quickLookImage",
                        "chat.menu.revealImage"])
    }
}
