#if DEBUG
import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CoreText
import Foundation
import Testing

/// The page tells the app its code font, its column, and whether the rest of its look is the one Metal draws (webviews
/// metalRows/look.ts). Up to 65217beb a chat in another look (a serif font, a larger text size) was drawn in the default one.
@MainActor @Suite("The page's look in Metal", .serialized)
struct AgentPaneMetalPageLookTests {
    typealias Reader = AgentPaneMetalPageReaderTests
    typealias Solo = AgentPaneMetalSoloTests

    private static let rows: [[String: Any]] = [["id": "a", "v": 1, "k": "text", "text": "Rake the beds.\n\n```\noak = 4\n```"], Reader.end]

    private static func post(_ chat: AgentPaneMetalPageReplay, _ n: Int, look: [String: Any], ops: [[String: Any]] = [], count: Int = 2) throws -> String {
        try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": n, "count": count, "ops": ops, "look": look])
    }

    /// The other suites' chats are drawn in the default look.
    private static func forget() { AgentPaneTailCache.shared.metalRows.wear(MacPageLook(plain: true)) }

    /// A look only the page draws is the page's to show: its transcript is back, whole, and Metal's is gone, until the look is the
    /// default one again. The chat's rows go on being taken meanwhile, so it comes back as it is by then.
    @Test(.timeLimit(.minutes(1)))
    func aLookMetalDoesNotDrawIsThePages() async throws {
        defer { Self.forget() }
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-look-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let chat = try AgentPaneMetalPageReplay(nil, solo: Solo.store(file: file)), pane = chat.pane, view = chat.side.view
        await chat.takes(try Reader.whole(Self.rows, session: chat.session, list: 1))
        #expect(view.superview === pane && Solo.pageMark(pane, scripts: []) == "solo")

        pane.needsLayout = false
        await chat.takes(try Self.post(chat, 1, look: ["plain": false]))
        #expect(pane.needsLayout)
        for _ in 0..<2 { chat.layOut(Solo.frame.size) }
        #expect(view.superview == nil && chat.side.cover.superview == nil && pane.metalOverPage == nil)
        #expect(Solo.pageMark(pane, scripts: []) == "split" && chat.side.on)

        let row: [String: Any] = ["id": "b", "v": 1, "k": "text", "text": "Then water them."]
        await chat.takes(try Self.post(chat, 2, look: ["plain": true], ops: [["op": "splice", "at": 1, "remove": 0, "rows": [row]]], count: 3))
        chat.layOut(Solo.frame.size)
        #expect(view.superview === pane && Solo.pageMark(pane, scripts: []) == "solo")
        #expect(chat.lines.contains { $0.hasPrefix("Then water them.") }, "\(chat.lines)")
    }

    /// A code font and a column come alone, and what is drawn is laid out in them.
    @Test(.timeLimit(.minutes(1)))
    func theCodeFontAndColumnAreThePages() async throws {
        defer { Self.forget() }
        let chat = try AgentPaneMetalPageReplay(nil, size: NSSize(width: 2400, height: 600)), document = chat.document
        await chat.takes(try Reader.whole(Self.rows, session: chat.session, list: 1))
        let code = try #require((0..<document.blockCount).first { document.displayText($0).contains("oak = 4") })
        func drawn() -> (families: Set<String>, left: CGFloat) {
            let laid = document.laidBlock(code).block
            let families = Set(laid.glyphs.map { CTFontCopyFamilyName(document.context.fonts.font($0.font)) as String })
            return (families, laid.lines.map(\.origin.x).min() ?? 0)
        }
        let before = drawn()
        #expect(before.families == ["Menlo"])
        await chat.takes(try Self.post(chat, 1, look: ["plain": true, "column": 960, "mono": ["Courier New", "monospace"]]))
        let after = drawn()
        #expect(after.families == ["Courier New"])
        // The column is 160 wider, half of it on each side.
        #expect(abs(before.left - after.left - 80) < 0.5, "\(before.left) then \(after.left)")
    }

    /// A chat opened before its page is there is drawn as its page had it last: not in Metal for a moment and then the page's.
    @Test(.timeLimit(.minutes(1)))
    func aLaunchKnowsTheLook() async throws {
        defer { Self.forget() }
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-page-look-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let session = "page-look-\(UUID().uuidString)", look = MacPageLook(plain: false, column: 960, mono: ["Menlo"])
        var list = AgentPaneMetalPageList()
        for post in try AgentPaneMetalPageReplay.steps("stopped", session: session)[0].posts {
            _ = list.take(try JSONDecoder().decode(AgentPaneMetalPageBatch.self, from: Data(post.utf8)))
        }
        let file = try #require(AgentPaneMetalRowSnapshots.encoded(list.rows, session: session, look: look))
        try file.write(to: state.appending(path: "kept.json"))
        let kept = AgentPaneMetalRowSnapshots()
        await kept.start(state).value
        #expect(kept.look == look)

        AgentPaneTailCache.shared.metalRows.wear(look)
        await AgentPaneTailCache.shared.metalRows.start(state).value
        let chat = try AgentPaneMetalPageReplay(nil, session: session)
        #expect(chat.side.yields && chat.side.view.superview == nil && chat.pane.metalOverPage == nil)
    }
}
#endif
