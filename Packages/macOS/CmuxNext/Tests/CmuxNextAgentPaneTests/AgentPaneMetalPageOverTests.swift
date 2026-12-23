import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CmuxNextPages
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// What the page draws over the Metal transcript by what the app tells it: the menu of a right click, the Reply chip over a
/// selection, a button's menu and the editor of a sent prompt. Metal had none of them.
@MainActor @Suite("Metal transcript, what the page puts over it", .serialized)
struct AgentPaneMetalPageOverTests {
    private typealias Replay = AgentPaneMetalPageReplay
    private typealias Reader = AgentPaneMetalPageReaderTests
    private typealias Room = AgentPaneMetalPageRoomTests
    private typealias Solo = AgentPaneMetalSoloTests
    private typealias Json = [String: Any]

    private static let fork: Json = ["id": "fork", "label": "Fork from here", "icon": "agent.fork"]
    private static let edit: Json = ["id": "edit", "label": "Edit", "icon": "action.edit"]
    private static let more: Json = ["id": "more", "label": "More", "icon": "action.more", "menu": true]
    private static let prompt = Room.row("p", "prompt", ["text": "Water the beds.", "buttons": [Room.copy, edit, fork]])
    private static let reply = Room.row("r", "text", ["text": "The beds are watered.", "above": 32])
    private static let footer = Room.row("f", "footer", ["buttons": [Room.copy, more], "shown": true, "above": 8])

    /// A chat of a prompt and its answer in a pane with Metal only, its page the pane's size.
    private func open() async throws -> (Replay, URL) {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-over-\(UUID().uuidString).json")
        let chat = try Replay(nil, solo: Solo.store(file: file))
        chat.pane.setFrameSize(Solo.frame.size)
        let page = try #require(chat.pane.page)
        page.frame = Solo.frame
        await chat.takes(try Reader.whole([Self.prompt, Self.reply, Self.footer], session: chat.session, list: 1))
        chat.frame()
        return (chat, file)
    }

    private func edits(_ chat: Replay, _ n: Int, _ row: Json) async throws {
        let splice: Json = ["op": "splice", "at": 0, "remove": 1, "rows": [row]]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 1, "n": n, "count": 3, "ops": [splice]]))
        chat.frame()
    }

    /// `rect` of the page, in the view: what the page draws there is over this part of the transcript.
    private func inView(_ rect: [Double], _ chat: Replay) throws -> CGRect {
        try #require(rect.count == 4)
        let page = try #require(chat.pane.page).frame, view = chat.side.view
        let box = AgentPaneView.sessionInfoOverlayRect(CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3]), page: page, zoom: view.zoom,
                                                       flipped: chat.pane.isFlipped)
        return view.convert(box, from: chat.pane)
    }

    private func near(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.02 && abs(a.minY - b.minY) < 0.02 && abs(a.width - b.width) < 0.02 && abs(a.height - b.height) < 0.02
    }

    /// The menu is the pane's own, for what the page says the pointer is on, after the engine's Copy of a selection.
    @Test(.timeLimit(.minutes(1))) func aRightClickOpensThePanesMenuForThePagesAnswer() async throws {
        let (chat, file) = try await open()
        defer { try? FileManager.default.removeItem(at: file) }
        let view = chat.side.view, viewport = view.surface.viewport
        let row = try #require(chat.rows.first { $0.text.hasPrefix("The beds") })
        let point = CGPoint(x: 40, y: row.top - viewport.offset + row.height - 10)
        view.surface.selection = viewport.menuSelection(at: point, now: nil)
        let words = try #require(view.surface.selectedText)
        let pointed = try #require(viewport.pointed(at: point, selection: view.surface.selection))
        let (shown, show) = AsyncStream.makeStream(of: [String].self)
        chat.side.rows.showMenu = { show.yield($0.items.map(\.title)) }

        #expect(view.onMenu?(pointed, view.inView(CGRect(origin: point, size: .zero)).origin) == true)
        let asked = try #require(try await chat.said("menu") as? [String: String])
        #expect(asked == ["id": "r", "selected": words])
        chat.pane.receiveContextMenuReport(["text": "The beds are watered.", "markdown": "The beds are watered.", "selection": words] as [String: Any])
        chat.pane.menuReports.reported()
        var menus = shown.makeAsyncIterator()
        let titles = try #require(await menus.next())
        #expect(titles.contains(PageWebView.copyTitle) && titles.contains(AgentPaneMenuStrings.copyMessage), "\(titles)")
    }

    /// What a press is of, by what the pointer is on.
    @Test func aRightClickNamesWhatItIsOn() {
        func asked(_ action: String?, link: String? = nil, place: String? = nil) -> [String?] {
            let menu = AgentPaneMetalPageRows.AskedMenu(TranscriptPointed(item: "r", place: place, action: action, link: link))
            return [menu.press, menu.at]
        }
        #expect(asked("press:path:12") == ["path:12", nil])
        #expect(asked("press:link:3", link: "https://example.com") == ["link:3", nil])
        #expect(asked(nil, link: "https://example.com") == ["link:https://example.com", nil])
        #expect(asked("block:4:open") == [nil, "4"] && asked("copy-code", place: "20") == [nil, "20"])
        #expect(asked("picture:a:b") == ["picture:a:b", nil] && asked("toggle") == [nil, nil])
    }

    /// The page is told what is selected and where after each frame that changed it, and that nothing is.
    @Test(.timeLimit(.minutes(1))) func aSelectionIsSaidWithItsPlace() async throws {
        let (chat, file) = try await open()
        defer { try? FileManager.default.removeItem(at: file) }
        let view = chat.side.view, surface = view.surface
        view.selectAll(nil)
        chat.frame()
        let said = try #require(try await chat.said("selected") as? Json)
        #expect(said["id"] as? String == "r" && said["text"] as? String == "Water the beds.\n\nThe beds are watered." && said["backward"] == nil)
        let rects = try #require(said["rects"] as? [[Double]]), drawn = surface.lastVisible
        let texts = drawn.filter { !$0.block.text.isEmpty }
        let expected = texts.compactMap { visible in visible.block.markRects(0..<visible.block.text.utf16.count).first.map { view.inView($0.offsetBy(dx: 0, dy: visible.y)) } }
        try #require(rects.count == 2 && expected.count == 2)
        for (rect, box) in zip(rects, expected) { #expect(near(try inView(rect, chat), box), "\(rect) \(box)") }
        // The chip covers no words, the footer's neither.
        #expect((said["lines"] as? [[Double]])?.count ?? 0 >= 2)
        let column = try #require(said["column"] as? [Double])
        #expect(column.first == rects[1][0] && column[1] > rects[0][0] + rects[0][2])

        surface.selection = nil
        chat.frame()
        #expect(try await chat.said("selected") is NSNull)
    }

    /// A button with a menu says where it is, as does Fork with Option down; no other does.
    @Test(.timeLimit(.minutes(1))) func aButtonWithAMenuSaysWhereItIs() async throws {
        let (chat, file) = try await open()
        defer { try? FileManager.default.removeItem(at: file) }
        let row = try #require(chat.rows.first { $0.item.id == "f" })
        let button = try #require(row.controls.first { $0.action == "more" })
        let press = try await chat.click(row.text, "more")
        #expect(press["id"] as? String == "f" && press["action"] as? String == "more")
        let from = try inView(try #require(press["from"] as? [Double]), chat)
        #expect(near(from, chat.side.view.inView(button.rect.offsetBy(dx: 0, dy: row.top - chat.side.view.surface.viewport.offset))))
        #expect(try await chat.click("Water", "copy")["from"] == nil)
        #expect(try Room.list([Self.prompt]).opens("fork", on: "p", withOption: true))
        #expect(try !Room.list([Self.prompt]).opens("fork", on: "p", withOption: false) && !Room.list([Self.prompt]).opens("edit", on: "p", withOption: true))
    }

    /// Edit leaves room for the page's editor in the bubble's place: 70 % of the column, on its right edge, as tall as the page says.
    /// The row stays where it is while that grows, and is the bubble again once the page has closed it.
    @Test(.timeLimit(.minutes(1))) func editLeavesRoomForThePagesEditor() async throws {
        let (chat, file) = try await open()
        defer { try? FileManager.default.removeItem(at: file) }
        let document = chat.document, view = chat.side.view, presenter = document.presenter
        func top(_ item: Int) -> Double { document.top(of: document.firstBlock(ofItem: item)) - view.surface.viewport.offset }
        let above = (prompt: top(0), reply: top(1))
        for (n, height) in [(1, 60.0), (2, 101.5)] {
            try await edits(chat, n, Room.row("p", "prompt", ["text": "", "editing": ["h": height]]))
            let said = try #require(try await chat.said("editing") as? Json)
            #expect(said["id"] as? String == "p")
            let place = try [said["x"], said["y"], said["w"]].map { try #require($0 as? Double) }
            let room = try inView(place + [height], chat), column = presenter.reach(width: document.context.width)
            #expect(abs(room.maxX - column.upperBound) < 0.02 && abs(room.width - 0.7 * (column.upperBound - column.lowerBound)) < 0.02)
            let row = try #require(view.surface.lastVisible.first)
            #expect(abs(Double(room.maxY) - row.y - Double(row.block.height)) < 0.02 && document.displayText(row.index).isEmpty)
            // One line in its bubble is 42.75 tall.
            #expect(top(0) == above.prompt && abs(top(1) - above.reply - (height - 42.75)) < 0.01)
        }
        try await edits(chat, 3, Self.prompt)
        #expect(try await chat.said("editing") is NSNull)
        #expect(chat.rows.first?.text == "Water the beds." && top(0) == above.prompt && top(1) == above.reply)
    }
}
#endif
