import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextPages
import CmuxNextWakeups
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// A chat as its pane gets it while the Metal transcript is on: each step's records as the transport hands them over, then
/// what the page posts for them (``AgentPaneMetalPageRows``), read back as the rows the Metal half draws.
///
/// The fixtures (`Tests/Fixtures/MetalTranscript/page-rows`) are invented chats run through the page's own code, which writes
/// them: `METAL_ROWS_RECORD=1 bun test test/metal-rows-posts.test.ts` in `webviews`. The page's tests fail when it would
/// post anything else, so both sides test one contract.
@MainActor
final class AgentPaneMetalPageReplay {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    struct Step {
        var label: String
        /// The press in the app that the posts answer.
        var press: [String: String]?
        var records: [[String: Any]]
        var posts: [String]
    }

    /// One drawn row: its words top to bottom (its buttons' when it has none), and where it is.
    struct Row {
        var item: TranscriptItem
        var text: String
        var top: Double
        var height: Double
        var controls: [PlacedControl]

        var words: String { text.isEmpty ? "[\(controls.map(\.label).joined(separator: ", "))]" : text }
        /// The middle of its first button.
        var button: Double { top + Double(controls.first?.rect.midY ?? 0) }
    }

    static let context = PageCallContext(page: PageDescriptor.agent.id)

    let session: String
    let steps: [Step]
    let pane: AgentPaneView
    let side: AgentPaneMetalSide
    /// The scripts the app ran in the page.
    private let scripts: AsyncStream<String>

    /// A chat of fixture `name` (none: the test posts its rows) in a new pane of `size`, its Metal half on. `session`: an
    /// earlier replay's chat, opened again, `wake` what its pane held then. `solo`: Metal only, by the pick in this store.
    init(_ name: String?, session: String? = nil, size: NSSize = NSSize(width: 800, height: 600), incognito: Bool = false,
         wake: AgentPaneWakeState? = nil, solo: TunableStore? = nil) throws {
        let id = session ?? "page-rows-\(UUID().uuidString)"
        self.session = id
        steps = try name.map { try Self.steps($0, session: id) } ?? []
        let file = try #require(AgentPageTestRoot.page)
        let model = AgentPaneModel(host: NoHost(), sessionId: id)
        model.sendIsIncognito = { incognito }
        model.pendingWake = wake
        pane = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: true, testRoot: true, chromium: nil))
        let (stream, sent) = AsyncStream.makeStream(of: String.self)
        scripts = stream
        pane.evaluateScript = { sent.yield($0) }
        side = try #require(AgentPaneMetalSide.side(of: pane, create: true))
        side.on = true
        if let solo { side.picks = AgentPaneMetalSoloTests.picks(solo) }
        layOut(size)
    }

    /// The fixture's steps, its chat's id replaced by `session`: the app's kept rows are by chat, and tests share them.
    static func steps(_ name: String, session: String) throws -> [Step] {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: tests.appending(path: "Fixtures/MetalTranscript/page-rows/\(name).json"), encoding: .utf8)
        let recorded = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let mine = text.replacingOccurrences(of: try #require(recorded["session"] as? String), with: session)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(mine.utf8)) as? [String: Any])
        return try (try #require(object["steps"] as? [[String: Any]])).map { step in
            Step(label: step["label"] as? String ?? "", press: step["press"] as? [String: String],
                 records: step["records"] as? [[String: Any]] ?? [],
                 posts: try (step["posts"] as? [[String: Any]] ?? []).map(AgentPaneMetalStreamReplay.frame))
        }
    }

    func layOut(_ size: NSSize) {
        _ = AgentPaneMetalSide.split(pane, NSRect(origin: .zero, size: size))
    }

    var document: TranscriptDocument { side.view.surface.document }

    /// The time the rows' clocks read (ms since 1970).
    var now: Double {
        get { document.clock() }
        set { document.clock = { newValue } }
    }

    func step(_ label: String) throws -> Step { try #require(steps.first { $0.label == label }) }

    /// Gives the pane what it gets up to step `label`: the records, then the page's posts, each answered.
    func play(_ label: String) async throws {
        let step = try step(label)
        AgentPaneMetalSide.feed(pane, try step.records.map {
            try AgentPaneMetalStreamReplay.frame(["jsonrpc": "2.0", "method": "_acpmux/event", "params": $0])
        })
        await side.feed?.settled()
        for post in step.posts { await takes(post) }
    }

    /// Sends the app one post that follows the last one, and waits for what it draws.
    func takes(_ batch: String) async {
        let lost = await post(batch)
        #expect(lost == false, "the app lost the page's list")
        await drawn()
    }

    /// Sends the app one post, as the page does; its answer: whether the page should send the whole list again.
    @discardableResult
    func post(_ batch: String) async -> Bool? {
        let answer = try? await pane.pageEvents?.call(AgentPageOps.namespace + "pane.metalRows", params: .object(["batch": .string(batch)]),
                                                      context: Self.context)
        return answer?["resync"]?.boolValue
    }

    /// Tells the app that the clipboard took what the press `action` on row `id` copies, as the page does.
    func copied(_ id: String, _ action: String, _ word: String) async {
        _ = try? await pane.pageEvents?.call(AgentPageOps.namespace + "pane.metalRows",
                                             params: .object(["copied": .object(["id": .string(id), "action": .string(action), "word": .string(word)])]),
                                             context: Self.context)
    }

    /// The buttons that say they did it, as "ROW: WORD".
    func done() -> [String] {
        (0..<document.blockCount).flatMap { block in
            document.laidBlock(block).block.controls.compactMap { control in
                side.view.surface.viewport.done(control, of: block).map { "\(document.items[Int(document.blocks[block].item)].id): \($0)" }
            }
        }
    }

    /// Waits for the changes already on their way to the main thread.
    func drawn() async {
        await withCheckedContinuation { done in MainDelivery().later { done.resume() } }
    }

    /// Presses control `action` of the row that says `words`, in Metal, and returns the press the page is given.
    func press(_ words: String, _ action: String) async throws -> [String: String] {
        try await press(try #require(rows.first { $0.text.hasPrefix(words) }, "no row says \(words): \(lines)"), action)
    }

    /// The same of `row`, which may have no words but its buttons'.
    func press(_ row: Row, _ action: String) async throws -> [String: String] {
        try #require(row.controls.contains { $0.action == action }, "\(row.words) has no \(action)")
        side.view.onControl?(row.item.id, action)
        for await script in scripts {
            for line in script.split(separator: "\n") {
                guard line.contains("CustomEvent('cmux-metal-rows'"), let start = line.range(of: "detail: "),
                      let end = line.range(of: " }));", options: .backwards) else { continue }
                let detail = line[start.upperBound..<end.lowerBound]
                // Whether the reader is at the chat's end is no press, nor what code to colour or which pictures to send.
                guard !detail.hasPrefix("{ following:") else { following.append(detail.contains("true")); continue }
                let said = try #require(try JSONSerialization.jsonObject(with: Data(detail.utf8)) as? [String: Any])
                guard let press = said as? [String: String], press["reader"] == nil else { continue }
                guard press["action"] == "near" else { return press }
                near.append(press["id"] ?? "")
            }
        }
        return [:]
    }

    /// What the page is next told that has `key`: all of it.
    func told(_ key: String) async throws -> [String: Any] {
        for await script in scripts {
            for line in script.split(separator: "\n") {
                guard let start = line.range(of: "{ detail: {\""), let end = line.range(of: " }));", options: .backwards) else { continue }
                let detail = Data(line[start.lowerBound..<end.lowerBound].dropFirst("{ detail: ".count).utf8)
                let said = try #require(try JSONSerialization.jsonObject(with: detail) as? [String: Any])
                if said[key] != nil { return said }
            }
        }
        return [:]
    }

    /// What the page is next told as `key`.
    func said(_ key: String) async throws -> Any? { try await told(key)[key] }

    /// Clicks the button `action` of the row that says `words`, or of the first that has one, where it is drawn; what the page is
    /// told of it.
    func click(_ words: String, _ action: String) async throws -> [String: Any] {
        let row = try #require(rows.first { $0.text.hasPrefix(words) && $0.controls.contains { $0.action == action } }, "no \(action) at \(words): \(lines)")
        for block in 0..<document.blockCount where document.items[Int(document.blocks[block].item)].id == row.item.id {
            guard let index = document.laidBlock(block).block.controls.firstIndex(where: { $0.action == action }) else { continue }
            side.view.press(TranscriptControlRef(block: block, index: index))
            return try await told("action")
        }
        throw CocoaError(.featureUnsupported)
    }

    /// The code the page is next asked the colours of: each card's or patch's row and its place in it.
    func inkAsk() async throws -> [String] {
        try #require(try await said("ink") as? [[String: String]]).map { "\($0["id"] ?? "") \($0["at"] ?? "")" }
    }

    /// The equations the page is next asked to typeset, those with a line of their own between two dollars each.
    func equationAsk() async throws -> [String] {
        try #require(try await said("math") as? [[String: Any]]).map { asked in
            let mark = asked["block"] as? Bool == true ? "$$" : "$"
            return mark + (asked["tex"] as? String ?? "") + mark
        }
    }

    /// The pictures of prompts the page is next asked for, by id.
    func pictureAsk() async throws -> [String] { try #require(try await said("pics") as? [String]) }

    /// Draws the frame the display's next refresh would, as far as a view in no window can.
    func frame() { side.view.surface.drawIfNeeded(layer: CAMetalLayer(), showsIndicator: false) }

    /// The row the page is next told the reader is on.
    func readerRow() async throws -> String { try #require(try await said("reader") as? String) }

    /// The rows the page was told the reader is near, and whether they are at the chat's end, up to the last press.
    private(set) var near: [String] = [], following: [Bool] = []

    /// The rows that draw something, top to bottom.
    var rows: [Row] {
        let document = document
        document.expire(0..<document.blockCount)
        var out: [Row] = []
        for index in 0..<document.blockCount {
            let laid = document.laidBlock(index).block
            guard !laid.text.isEmpty || !laid.controls.isEmpty else { continue }
            let item = document.items[Int(document.blocks[index].item)]
            let controls = laid.controls.filter { !$0.label.isEmpty }
            if let last = out.indices.last, out[last].item.id == item.id {
                out[last].text += (out[last].text.isEmpty ? "" : "\n") + laid.text
                out[last].controls += controls
                out[last].height += Double(laid.height)
            } else {
                out.append(Row(item: item, text: laid.text, top: 0, height: Double(laid.height), controls: controls))
            }
        }
        // Tops once every height is laid out.
        for at in out.indices {
            let item = document.items.firstIndex { $0.id == out[at].item.id } ?? 0
            out[at].top = document.top(of: document.firstBlock(ofItem: item))
        }
        return out
    }

    /// What the rows say.
    var lines: [String] { rows.map(\.words) }

    /// The top of the row that says `words`, in the view.
    func place(of words: String) throws -> Double {
        let row = try #require(rows.first { $0.text.hasPrefix(words) }, "no row says \(words): \(lines)")
        return row.top - side.view.surface.viewport.offset
    }
}
#endif
