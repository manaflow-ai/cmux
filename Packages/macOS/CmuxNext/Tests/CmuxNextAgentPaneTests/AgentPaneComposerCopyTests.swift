import AppKit
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The user, 2026-11-01: "i wanna be able to select all in composer which also selects all the
/// attachments as the copy as well". The composer's Copy or Cut of a selection with attachments
/// sends `composer.copy {text, items}`; the host puts the text, then each attachment as a file, on
/// the pasteboard, as Claude desktop does. The items are recorded, never written: the CI Macs'
/// pasteboard server answers inconsistently (HomePasteAnywhereTests), and the user's clipboard is
/// never touched.
@MainActor @Suite(.serialized)
struct AgentPaneComposerCopyTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// A real 2×2 PNG.
    private static let png: Data = {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        return rep?.representation(using: .png, properties: [:]) ?? Data()
    }()

    private final class Effects {
        var copied: [[NSPasteboardItem]] = []
    }

    private static func errorCode(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    private static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("composer-copy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func model(_ folder: URL) -> (AgentPaneModel, Effects) {
        let model = AgentPaneModel(host: NoHost())
        let effects = Effects()
        model.replyLinks.imageFolder = folder.appendingPathComponent("copies", isDirectory: true)
        model.replyLinks.copyItems = { effects.copied.append($0); return true }
        model.replyLinks.copyItem = { _ in Issue.record("composer.copy wrote a single item"); return false }
        return (model, effects)
    }

    private static func fileURL(_ item: NSPasteboardItem) -> URL? {
        item.string(forType: .fileURL).flatMap(URL.init(string:))
    }

    // MARK: The contract

    @Test func theRequestTakesTextAndAnyNumberOfItemsOfOnePayloadEach() throws {
        let png = ["name": "chart.png", "mimeType": "image/png", "data": Self.png.base64EncodedString()]
        let request = try #require(AgentPaneReplyRequest(method: "composer.copy", params: [
            "text": "see these",
            "items": [png, ["name": "notes.md", "mimeType": "text/markdown", "text": "# hi"],
                      ["name": "a", "mimeType": "", "path": "/tmp/a"]],
        ]))
        guard case .copyComposer(let text, let items) = request else { Issue.record("\(request)"); return }
        #expect(text == "see these")
        #expect(items.map(\.name) == ["chart.png", "notes.md", "a"])
        #expect(items[1].payload == .text("# hi"))
        #expect(items[2].payload == .path("/tmp/a"))
        #expect(!request.isPassive)
        // The text may be empty: a selection of attachments only.
        #expect(AgentPaneReplyRequest(method: "composer.copy", params: ["text": "", "items": [png]]) != nil)
        #expect(AgentPaneReplyRequest(method: "composer.copy", params: ["text": "", "items": Array(repeating: png, count: 128)]) != nil)

        let refused: [[String: Any]] = [
            [:],
            ["text": "x"],
            ["items": [png]],
            ["text": "x", "items": []],
            ["text": "x", "items": [png], "extra": 1],
            ["text": 1, "items": [png]],
            ["text": "a\u{0}b", "items": [png]],
            ["text": "x", "items": ["not an object"]],
            // An unknown key, no payload, two payloads, a missing name or type.
            ["text": "x", "items": [["name": "a", "mimeType": "text/plain", "text": "a", "url": "https://a.example"]]],
            ["text": "x", "items": [["name": "a", "mimeType": "text/plain"]]],
            ["text": "x", "items": [["name": "a", "mimeType": "text/plain", "text": "a", "path": "/tmp/a"]]],
            ["text": "x", "items": [["mimeType": "text/plain", "text": "a"]]],
            ["text": "x", "items": [["name": "a", "text": "a"]]],
            // A relative path, empty data, a NUL in a name, a name over 255 bytes.
            ["text": "x", "items": [["name": "a", "mimeType": "", "path": "tmp/a"]]],
            ["text": "x", "items": [["name": "a", "mimeType": "image/png", "data": ""]]],
            ["text": "x", "items": [["name": "a\u{0}", "mimeType": "text/plain", "text": "a"]]],
            ["text": "x", "items": [["name": String(repeating: "n", count: 256), "mimeType": "text/plain", "text": "a"]]],
        ]
        for params in refused {
            #expect(AgentPaneReplyRequest(method: "composer.copy", params: params) == nil, "\(params)")
        }
    }

    // MARK: The copy

}
