import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The pictures prompts were sent with come from the page as the reader nears them, and a long prompt opens there.
@Suite("Metal transcript, what a prompt was sent with, from the page", .serialized)
@MainActor
struct AgentPaneMetalPagePictureTests {
    typealias Replay = AgentPaneMetalPageReplay
    typealias Reader = AgentPaneMetalPageReaderTests
    typealias Markdown = AgentPaneMetalPageMarkdownTests

    private static func picture(_ id: String) -> [String: Any] { ["p": "pic", "id": id, "w": 120, "h": 60, "label": "The bed", "press": "pic:\(id)"] }

    private static func prompt(_ id: String, _ more: [String: Any]) -> [String: Any] {
        more.merging(["id": id, "v": 1, "k": "prompt", "seq": 1]) { mine, _ in mine }
    }

    private static func data() throws -> String {
        let context = try #require(CGContext(data: nil, width: 240, height: 120, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage()), png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        return "data:image/png;base64," + png.base64EncodedString()
    }

    private static func post(_ chat: Replay, _ n: Int, _ more: [String: Any]) throws -> String {
        try AgentPaneMetalStreamReplay.frame(more.merging(["s": chat.session, "g": 1, "n": n]) { mine, _ in mine })
    }

    @Test(.timeLimit(.minutes(1)))
    func thePageIsAskedForThePicturesNearTheReader() async throws {
        let chat = try Replay(nil), far = Array(repeating: "A long walk past the beds.", count: 80).joined(separator: "\n")
        let words: [String: Any] = ["b": "w", "i": ["Look: ", ["t": "", "piece": Self.picture("in")]]]
        let rows = [Self.prompt("first", ["over": [["look": "placed", "pieces": [Self.picture("far")]]]]), Markdown.reply("walk", [Markdown.paragraph(far)]),
                    Self.prompt("last", ["md": [words], "over": [["look": "images", "pieces": [Self.picture("over")]]]]), Reader.end]
        try await chat.takes(Reader.whole(rows, session: chat.session, list: 1))
        chat.frame()
        #expect(try await Set(chat.pictureAsk()) == ["in", "over"])
        // Each ask takes the place of the one before: it names what is still to come too.
        let answer: [String: Any] = ["id": "in", "w": 120, "h": 60, "data": try Self.data()]
        try await chat.takes(Self.post(chat, 1, ["count": rows.count, "ops": [Any](), "pics": [answer]]))
        while chat.document.context.pictures["sent:in"] == nil { await Task.yield() }
        #expect(chat.document.context.pictures["sent:in"] == CGSize(width: 120, height: 60))
        chat.side.view.surface.setOffset(0, byReader: true)
        chat.frame()
        #expect(try await Set(chat.pictureAsk()) == ["far", "over"])
    }

    /// A picture a call returned comes with its line and is asked for as a prompt's is; a press on it, and a right click, name it as the
    /// page does. Open, what the call was asked stands 8 under it, as it does under its last row.
    @Test(.timeLimit(.minutes(1)))
    func aCallsPictureComesWithItsLine() async throws {
        let chat = try Replay(nil), leaf: [String: Any] = ["src": "", "id": "held:leaf", "alt": "Looked at a leaf", "w": 880, "h": 520, "press": "pic:held:leaf"]
        func line(_ more: [String: Any]) -> [String: Any] {
            more.merging(["id": "call", "v": 1, "k": "line", "label": "Looked at a leaf", "icon": "tool.read", "toggle": "toggle"]) { mine, _ in mine }
        }
        try await chat.takes(Reader.whole([line(["pictures": [leaf]]), Reader.end], session: chat.session, list: 1))
        chat.frame()
        #expect(try await chat.pictureAsk() == ["held:leaf"])
        #expect(try await chat.press("Looked", "press:pic:held:leaf") == ["id": "call", "action": "pic:held:leaf"])
        let viewport = chat.side.view.surface.viewport, chip = try #require(viewport.frame(of: TranscriptControlRef(block: 0, index: 1)))
        let pointed = try #require(viewport.pointed(at: CGPoint(x: chip.midX, y: chip.midY), selection: nil))
        #expect(AgentPaneMetalPageRows.AskedMenu(pointed).press == "pic:held:leaf")

        let field: [String: Any] = ["id": "call:in:bed", "v": 1, "k": "field", "head": "Input", "label": "bed", "text": "north", "look": "value"]
        func heights(_ call: [String: Any], _ n: Int) async throws -> [Double] {
            let ops: [[String: Any]] = [["op": "splice", "at": 0, "remove": n == 1 ? 1 : 2, "rows": [call, field]]]
            try await chat.takes(Self.post(chat, n, ["count": 3, "ops": ops]))
            return chat.rows.map(\.height)
        }
        let shown = try await heights(line(["open": true, "pictures": [leaf]]), 1), picture = try #require(chat.document.laidBlock(0).block.pictures.first)
        #expect(picture.frame.width == 320 && abs(picture.frame.height - 189.09) < 0.01 && !picture.fills)
        let plain = try await heights(line(["open": true]), 2)
        try #require(shown.count == 2 && plain.count == 2)
        #expect(abs(shown[0] - plain[0] - (4 + 189.09 + 8)) < 0.01 && shown[1] == plain[1] - 2, "\(shown) and \(plain)")
    }

    /// A small drawing's data URL may hold its characters as they are.
    @Test func aDrawingsAddressNeedNotBeBase64() async throws {
        let svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"40\" height=\"20\"><rect width=\"40\" height=\"20\" fill=\"%234CA05A\"/></svg>"
        #expect(AgentPaneMetalPictures.bytes(in: "data:image/svg+xml;utf8," + svg) == Data(svg.replacingOccurrences(of: "%23", with: "#").utf8))
        #expect(AgentPaneMetalPictures.bytes(in: "data:text/plain,100%25%20%C3%A9%") == Data("100% \u{E9}%".utf8))
        #expect(AgentPaneMetalPictures.bytes(in: "data:text/plain;base64,YmVk") == Data("bed".utf8) && AgentPaneMetalPictures.bytes(in: "data:") == nil)
        let drawn = await AgentPaneMetalPictures.decode("data:image/svg+xml;utf8," + svg)
        #expect(drawn?.size == CGSize(width: 40, height: 20))
    }

    /// Show more is the page's to answer: the prompt comes again, open.
    @Test(.timeLimit(.minutes(1)))
    func aLongPromptOpensThroughThePage() async throws {
        let chat = try Replay(nil), text = (1 ... 40).map { "Line \($0) of the plan" }.joined(separator: "\n")
        var row = Self.prompt("ask", ["text": text, "toggle": "prompt", "open": false, "fold": ["more": "Show more", "less": "Show less"]])
        try await chat.takes(Reader.whole([row, Reader.end], session: chat.session, list: 1))
        // Heights are guesses until the rows are laid out.
        _ = chat.lines
        let folded = chat.document.totalHeight
        #expect(try await chat.press("Line 1", "toggle") == ["id": "ask", "action": "prompt"])
        (row["open"], row["v"]) = (true, 2)
        try await chat.takes(Self.post(chat, 1, ["count": 2, "ops": [["op": "splice", "at": 0, "remove": 1, "rows": [row]]]]))
        #expect(chat.rows.first?.controls.map(\.label) == ["Show less"])
        #expect(chat.document.totalHeight - folded == 20 * 22.75)
    }
}
#endif
