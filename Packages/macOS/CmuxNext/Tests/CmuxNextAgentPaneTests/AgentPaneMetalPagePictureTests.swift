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
