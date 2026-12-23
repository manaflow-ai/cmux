import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The rows the page lays out itself (webviews metalRows/face.ts), as the app takes them: what each press of one is called on the way
/// back, what the page hears of the pointer on it, and its colours, which come beside the rows.
@MainActor @Suite("Metal transcript, the rows the page laid out", .serialized)
struct AgentPaneMetalPageFaceTests {
    private typealias Replay = AgentPaneMetalPageReplay
    private typealias Room = AgentPaneMetalPageRoomTests
    private typealias Solo = AgentPaneMetalSoloTests
    private typealias Json = [String: Any]

    /// "Shed asked for seeds", which opens to the message: the name opens their chat and has a card, then buttons that copy, open a
    /// menu and stop the work.
    private static let face: Json = [
        "w": 740, "h": 24,
        "at": [
            ["r": [0, 0, 740, 24], "c": 0, "on": [[0, 3]], "round": 6],
            ["r": [2, 4, 16, 16], "c": 1, "d": "M0 8a8 8 0 1 0 16 0a8 8 0 1 0-16 0z", "o": [1, 1, 0, 0]],
            ["r": [24, 4, 30, 16], "c": 1, "on": [[1, 2]], "t": "Shed", "px": 13, "wt": 500],
            ["r": [58, 4, 90, 16], "c": 2, "t": "asked for seeds", "px": 13, "wt": 400, "gap": " "],
        ] as [Json],
        "spots": [
            ["r": [[0, 0, 740, 24]], "press": "open", "label": "Show the message"],
            ["r": [[24, 4, 30, 16]], "press": "b1", "label": "Open shed's chat", "card": true],
            ["r": [[600, 2, 20, 20]], "press": "copy", "label": "Copy"],
            ["r": [[640, 2, 20, 20]], "press": "b3", "label": "More", "menu": true],
            ["r": [[680, 2, 20, 20]], "press": "b4", "label": "Stop"],
        ] as [Json],
    ]
    private static let paints: Json = ["from": 0, "list": [[0, 0, 0, 0], [255, 0, 0, 1], [0, 255, 0, 1], [0, 0, 255, 0.5]]]
    private static let rows: [Json] = [Room.row("sent", "face", ["label": "Shed asked for seeds", "toggle": "open", "buttons": [Room.copy], "face": face]),
                                       Room.row("end", "end")]

    private static func post(_ chat: Replay, _ n: Int, _ rows: [Json]? = nil, _ fields: Json = [:]) throws -> String {
        let ops: [Json] = rows.map { [["op": "splice", "at": 0, "remove": 0, "rows": $0]] } ?? []
        let batch: Json = ["s": chat.session, "g": 1, "n": n, "count": Self.rows.count, "ops": ops]
        return try AgentPaneMetalStreamReplay.frame(batch.merging(fields) { $1 })
    }

    private func open(solo file: URL) async throws -> Replay {
        let chat = try Replay(nil, solo: Solo.store(file: file))
        chat.pane.setFrameSize(Solo.frame.size)
        try #require(chat.pane.page).frame = Solo.frame
        await chat.takes(try Self.post(chat, 0, Self.rows, ["paints": Self.paints]))
        chat.frame()
        return chat
    }

    private static func paintsDrawn(_ chat: Replay) -> [[Float]] {
        chat.side.presenter.palette(dark: false).paints.map { [$0.r, $0.g, $0.b, $0.a] }
    }

    /// Each press goes to the page by the name it gave it: the row's own as its toggle, a button's with where a menu is to open.
    @Test(.timeLimit(.minutes(1))) func eachPressIsThePages() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-face-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let chat = try await open(solo: file), view = chat.side.view
        #expect(chat.lines == ["Shed asked for seeds"])
        let controls = chat.document.laidBlock(0).block.controls
        #expect(controls.map(\.action) == ["toggle", "press:b1", "copy", "menu:b3", "press:b4"])
        var told: [[String]] = [], from: [[Double]?] = []
        for index in controls.indices {
            view.press(TranscriptControlRef(block: 0, index: index))
            let said = try await chat.told("action")
            told.append([said["id"] as? String ?? "", said["action"] as? String ?? ""])
            from.append(said["from"] as? [Double])
        }
        #expect(told == ["open", "b1", "copy", "b3", "b4"].map { ["sent", $0] })
        let menu = try #require(view.surface.viewport.frame(of: TranscriptControlRef(block: 0, index: 3)))
        #expect(from.map { $0 == nil } == [true, true, true, false, true])
        #expect(from[3] == AgentPaneMetalPageRows.onPage(menu, of: view, in: chat.pane))
    }

    /// The page hears which of the row's spots the pointer is on, when it has a card there, and which a right click is on.
    @Test(.timeLimit(.minutes(1))) func thePageHearsWhichSpotItIs() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-face-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let chat = try await open(solo: file), view = chat.side.view, viewport = view.surface.viewport
        let name = try #require(viewport.frame(of: TranscriptControlRef(block: 0, index: 1)))
        view.onPointer?(.moved(CGPoint(x: name.midX, y: name.midY)))
        let on = try #require((try await chat.said("hover") as? Json)?["on"] as? Json)
        #expect(on["id"] as? String == "sent" && on["press"] as? String == "spot:1")
        #expect(on["from"] as? [Double] == AgentPaneMetalPageRows.onPage(name, of: view, in: chat.pane))
        let row = try #require(viewport.pointed(at: CGPoint(x: name.maxX + 40, y: name.midY), selection: nil))
        let asked = [try #require(viewport.pointed(at: CGPoint(x: name.midX, y: name.midY), selection: nil)), row].map { AgentPaneMetalPageRows.AskedMenu($0) }
        #expect(asked.map(\.press) == ["spot:1", "spot:0"] && asked.map(\.id) == ["sent", "sent"])
    }

    /// Colours come with the first list, a few more after it, and all of them again in another theme, with no row sent.
    @Test(.timeLimit(.minutes(1))) func itsColoursComeOnTheirOwn() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-face-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let chat = try await open(solo: file)
        let first: [[Float]] = [[0, 0, 0, 0], [1, 0, 0, 1], [0, 1, 0, 1], [0, 0, 1, 0.5]]
        #expect(Self.paintsDrawn(chat) == first)
        await chat.takes(try Self.post(chat, 1, nil, ["paints": ["from": 4, "list": [[255, 255, 255, 1]]] as Json]))
        #expect(Self.paintsDrawn(chat) == first + [[1, 1, 1, 1]])
        await chat.takes(try Self.post(chat, 2, nil, ["paints": ["from": 0, "list": [[0, 0, 0, 0], [0, 255, 255, 1]]] as Json]))
        #expect(Self.paintsDrawn(chat) == [[0, 0, 0, 0], [0, 1, 1, 1]])
        #expect(chat.document.isLaidOut(0))
    }

    /// A list of the page's that begins anew says each row again, in places of a colour table that is new too: what stands there with the
    /// same words is drawn as this one has it. It kept the colours' old places, and an old picture or mark.
    @Test(.timeLimit(.minutes(1))) func aNewListHasItsOwn() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-face-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let chat = try await open(solo: file)
        var face = Self.face, pieces = try #require(face["at"] as? [Json])
        pieces[3]["c"] = 1
        face["at"] = pieces
        var row = Self.rows[0]
        row["face"] = face
        let ops: [Json] = [["op": "splice", "at": 0, "remove": 0, "rows": [row, Self.rows[1]]]]
        await chat.takes(try AgentPaneMetalStreamReplay.frame(["s": chat.session, "g": 2, "n": 0, "count": 2, "ops": ops, "paints": Self.paints]))
        #expect(chat.lines == ["Shed asked for seeds"])
        #expect(chat.document.items.first?.face?.at.map(\.c) == [0, 1, 1, 1])
    }

    /// The next launch draws the kept rows in the colours they had, before the page has any.
    @Test(.timeLimit(.minutes(1))) func aLaunchHasTheirColours() async throws {
        let state = FileManager.default.temporaryDirectory.appending(path: "metal-face-launch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let session = "page-face-\(UUID().uuidString)", list = try Room.list(Self.rows)
        let colors = [RGBA(0, 0, 0, 0), RGBA(1, 0, 0, 1), RGBA(0, 1, 0, 1), RGBA(0, 0, 1, 0.5), RGBA(1, 1, 1, 1)]
        let kept = try #require(AgentPaneMetalRowSnapshots.encoded(list.rows, session: session, paints: colors))
        try kept.write(to: state.appending(path: "kept.json"))
        await AgentPaneTailCache.shared.metalRows.start(state).value
        let chat = try Replay(nil, session: session)
        #expect(chat.lines == ["Shed asked for seeds"])
        #expect(Self.paintsDrawn(chat) == [[0, 0, 0, 0], [1, 0, 0, 1], [0, 1, 0, 1], [0, 0, 1, 0.5]], "only those the rows have")
    }
}
#endif
