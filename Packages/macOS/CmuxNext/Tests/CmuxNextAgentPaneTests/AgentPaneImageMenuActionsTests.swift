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
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// A real 2×2 PNG.
    private static let png: Data = {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }()
    private static let pngSource = "data:image/png;base64," + png.base64EncodedString()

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
