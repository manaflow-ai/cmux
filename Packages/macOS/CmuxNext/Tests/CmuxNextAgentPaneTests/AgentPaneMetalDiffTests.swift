import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The Metal transcript against React's, at the product boundary: the same records in, what each draws out.
///
/// The bun driver (`scripts/cmux-next/metal-transcript-diff.sh driver`, webviews `sim/metal/README.md`) makes the
/// chats (seeded adversarial streams, the committed fixtures and the simulator's scenarios), folds each with React's
/// own reducer, turn view and row components, and asks this side to replay the same frames: through the feed the
/// page's frames reach (``AgentPaneMetalFeed``), into a real ``MetalTranscriptNSView``, one record a step, at a wide
/// width, a narrow one and a resize mid-stream. After every step this side answers with the view's items (what each
/// draws) and the frame's geometry faults; the driver compares the rows, shrinks any failure to its smallest chat and
/// exits 1 naming the first row that differs.
enum MetalDiff {
    /// The checkout this file is in.
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// Runs the driver with `arguments`, answering every replay it asks for; its exit status and its report.
    @MainActor
    static func run(_ arguments: [String]) async throws -> (status: Int32, report: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appendingPathComponent("scripts/cmux-next/metal-transcript-diff.sh").path, "driver"]
            + arguments
        process.currentDirectoryURL = root
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
        let writer = input.fileHandleForWriting
        func send(_ object: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: object)
            data.append(0x0A)
            try writer.write(contentsOf: data)
        }
        try send(["op": "hello", "marks": [
            "open": MacAgentPaneMarks.open, "hidden": MacAgentPaneMarks.hidden, "card": MacAgentPaneMarks.card,
            "field": MacAgentPaneMarks.field, "wrapped": MacAgentPaneMarks.wrapped, "date": MacAgentPaneMarks.date,
            "message": MacAgentPaneMarks.message, "unprompted": MacAgentPaneMarks.unprompted,
        ]])
        var report = ""
        // Protocol lines start with "\u{1}MD "; anything else the driver's libraries print goes to the log.
        for try await line in output.fileHandleForReading.bytes.lines {
            guard line.hasPrefix("\u{1}MD ") else { print(line); continue }
            let object = try JSONSerialization.jsonObject(with: Data(line.dropFirst(4).utf8)) as? [String: Any] ?? [:]
            switch object["op"] as? String {
            case "replay" where object["kind"] as? String == "posts": try send(try await replayPosts(object))
            case "replay": try send(try await replay(object))
            case "done":
                report = object["report"] as? String ?? ""
                try? writer.close()
            default: continue
            }
        }
        process.waitUntilExit()
        return (process.terminationStatus, report)
    }

    /// Changes the feed made, in order, for the main actor to apply.
    nonisolated final class Changes: @unchecked Sendable {  // the lock guards `list`
        private let lock = NSLock()
        private var list: [AgentPaneMetalFeed.Change] = []
        func add(_ change: AgentPaneMetalFeed.Change) { lock.withLock { list.append(change) } }
        func drain() -> [AgentPaneMetalFeed.Change] { lock.withLock { defer { list = [] }; return list } }
    }

    /// One replay: the request's steps (each a batch of page frames) through a fresh feed and view per layout (its
    /// `width`, `height`, and a resize to `resizeWidth` before step `resizeAt`).
    @MainActor
    static func replay(_ request: [String: Any]) async throws -> [String: Any] {
        let steps = request["steps"] as? [[String]] ?? []
        let layouts = (request["layouts"] as? [[String: Any]] ?? [["width": 900, "height": 700]]).map { layout in
            layout.compactMapValues { ($0 as? NSNumber)?.doubleValue }
        }
        let session = request["session"] as? String, harness = request["harness"] as? String
        var answers: [[String: Any]] = []
        for (number, layout) in layouts.enumerated() {
            let presenter = MacAgentPanePresenter()
            let view = try #require(MetalTranscriptNSView(presenter: presenter))
            view.setFrameSize(NSSize(width: layout["width"] ?? 900, height: layout["height"] ?? 700))
            view.surface.viewport.scale = 2
            let changes = Changes()
            let feed = AgentPaneMetalFeed { change, _ in changes.add(change) }
            var shown: [[String: Any]] = []
            var drawn: [[String: Any]] = []
            var faults: [[String: Any]] = []
            for (index, frames) in steps.enumerated() {
                if let at = layout["resizeAt"], Int(at) == index {
                    view.setFrameSize(NSSize(width: layout["resizeWidth"] ?? 320, height: layout["height"] ?? 700))
                }
                feed.take(frames, session: session, harness: harness)
                await feed.settled()
                for change in changes.drain() { apply(change, to: view) }
                let visible = view.surface.viewport.frame().blocks
                faults += MetalDiffGeometry.faults(visible, view: view, step: index)
                if number == 0 { drawn.append(items(view.surface.document, since: &shown)) }
            }
            answers.append(["steps": drawn, "faults": faults, "width": layout["width"] ?? 0])
        }
        return ["id": request["id"] ?? 0, "layouts": answers]
    }

    /// One replay of the page's posts (`kind: posts`): each step's posts, as the page made them for the same records, into a
    /// real pane whose Metal half draws the page's rows (``AgentPaneMetalPageReplay``), per layout. After every step: the rows
    /// the half draws (each item's words, or its buttons' labels when it has none, and its box), the frame's geometry faults,
    /// and the posts the app answered with a resync.
    @MainActor
    static func replayPosts(_ request: [String: Any]) async throws -> [String: Any] {
        #if DEBUG || CMUX_BENCH_HOOKS
        let steps = request["steps"] as? [[String]] ?? []
        let layouts = (request["layouts"] as? [[String: Any]] ?? [["width": 900, "height": 700]]).map { layout in
            layout.compactMapValues { ($0 as? NSNumber)?.doubleValue }
        }
        let session = request["session"] as? String ?? ""
        var answers: [[String: Any]] = []
        for layout in layouts {
            let height = layout["height"] ?? 700
            let chat = try AgentPaneMetalPageReplay(nil, size: NSSize(width: layout["width"] ?? 900, height: height))
            var shown: [[String: Any]] = [], drawn: [[String: Any]] = [], faults: [[String: Any]] = [], lost: [[String: Any]] = []
            for (index, posts) in steps.enumerated() {
                if let at = layout["resizeAt"], Int(at) == index { chat.layOut(NSSize(width: layout["resizeWidth"] ?? 320, height: height)) }
                for (number, post) in posts.enumerated() {
                    let mine = session.isEmpty ? post : post.replacingOccurrences(of: session, with: chat.session)
                    if await chat.post(mine) == true { lost.append(["step": index, "post": number]) }
                    await chat.drawn()
                }
                await chat.drawn()
                let view = chat.side.view
                faults += MetalDiffGeometry.faults(view.surface.viewport.frame().blocks, view: view, step: index)
                let now = rows(chat.document)
                var keep = 0
                while keep < min(now.count, shown.count), NSDictionary(dictionary: now[keep]).isEqual(to: shown[keep]) { keep += 1 }
                drawn.append(["keep": keep, "rows": Array(now[keep...]), "count": now.count])
                shown = now
            }
            answers.append(["steps": drawn, "faults": faults, "lost": lost, "width": layout["width"] ?? 0])
        }
        return ["id": request["id"] ?? 0, "layouts": answers]
        #else
        return ["id": request["id"] ?? 0, "layouts": [[String: Any]]()]
        #endif
    }

    /// The rows a document draws, top to bottom: each item that draws words or a labelled button, with its words, its buttons'
    /// labels and its box.
    @MainActor
    static func rows(_ document: TranscriptDocument) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var last: String?
        for index in 0..<document.blockCount {
            let laid = document.laidBlock(index).block
            let labels = laid.controls.map(\.label).filter { !$0.isEmpty }
            guard !laid.text.isEmpty || !labels.isEmpty else { continue }
            let id = document.items[Int(document.blocks[index].item)].id
            if id == last, var row = out.popLast() {
                let text = row["text"] as? String ?? ""
                row["text"] = text.isEmpty ? laid.text : laid.text.isEmpty ? text : text + "\n" + laid.text
                row["labels"] = (row["labels"] as? [String] ?? []) + labels
                row["height"] = (row["height"] as? Double ?? 0) + Double(laid.height)
                out.append(row)
            } else {
                out.append(["id": id, "text": laid.text, "labels": labels, "top": document.top(of: index), "height": Double(laid.height)])
            }
            last = id
        }
        return out
    }

    /// What ``AgentPaneMetalSide``'s `apply` does with a change (its images aside: a picture's size is in its item).
    @MainActor
    static func apply(_ change: AgentPaneMetalFeed.Change, to view: MetalTranscriptNSView) {
        switch change {
        case .reset(let items, _): view.setItemsKeepingPlace(items)
        case .ops(let ops, let kept):
            view.keepingItem(kept) {
                for op in ops {
                    switch op {
                    case .append(let item): view.append([item])
                    case .appendText(let bytes): view.appendText(bytes)
                    case .replace(let index, let item): view.replaceItem(at: index, with: item)
                    case .splice(let range, let items): view.splice(range, with: items)
                    case .text(let index, let bytes): view.appendText(bytes, toItem: index)
                    case .leaves(let index, let change): view.replaceLeaves(ofItem: index, change.range, with: change.text)
                    case .ink(let index, let card, let ink): view.setInk(ink, ofItem: index, card: card)
                    case .image, .rebuild: break
                    }
                }
            }
        }
    }

    /// The view's items after a step, as the ones that changed since the last step (`keep`: how many before them
    /// are the same). Each with what its blocks draw: their display text, and whether any ink shows.
    @MainActor
    static func items(_ document: TranscriptDocument, since shown: inout [[String: Any]]) -> [String: Any] {
        var now: [[String: Any]] = []
        for (index, item) in document.items.enumerated() {
            let blocks = document.itemRange(ofItem: index)
            var words: [String] = []
            var ink = false
            for block in blocks.prefix(400) {
                let laid = document.laidBlock(block).block
                if !laid.text.isEmpty { words.append(laid.text) }
                ink = ink || !laid.glyphs.isEmpty || !laid.rects.isEmpty || !laid.icons.isEmpty || laid.imageFrame != nil
            }
            now.append([
                "id": item.id, "role": Int(item.role.rawValue), "kind": Int(item.kind.rawValue), "title": item.title,
                "status": Int(item.status.rawValue), "text": String(decoding: item.text, as: UTF8.self),
                "image": [item.imageSize.width, item.imageSize.height], "drawn": words.joined(separator: "\n"),
                "ink": ink, "blocks": blocks.count,
            ])
        }
        var keep = 0
        while keep < min(now.count, shown.count), NSDictionary(dictionary: now[keep]).isEqual(to: shown[keep]) { keep += 1 }
        defer { shown = now }
        return ["keep": keep, "items": Array(now[keep...]), "count": now.count]
    }
}

/// What a frame must hold whatever it draws: blocks placed one under the next at their laid-out heights, each
/// block's text baselines and shapes inside its height, no band past the presenter's largest room with nothing drawn between two drawn
/// blocks, and the viewport's foot covered while it follows the bottom.
enum MetalDiffGeometry {
    /// The presenter's largest room between two rows (MacAgentPanePresenter `gapAbove`: 32, a turn another agent
    /// started 29 more, a fold over a prompt 4 more) and a block's own padding under its ink.
    static let room: Double = 96

    @MainActor
    static func faults(_ visible: [TranscriptViewport.VisibleBlock], view: MetalTranscriptNSView, step: Int) -> [[String: Any]] {
        let document = view.surface.document, viewport = view.surface.viewport
        let pixel = 1 / max(1, viewport.scale) + 0.01
        var out: [[String: Any]] = []
        func fault(_ what: String, _ block: Int, _ detail: String) {
            let item = Int(document.blocks[block].item)
            out.append(["step": step, "what": what, "item": document.items[item].id, "itemIndex": item, "block": block,
                        "width": Double(document.context.width), "detail": detail])
        }
        var lastInk: (bottom: Double, block: Int)?
        for (position, shown) in visible.enumerated() {
            let laid = shown.block, height = Double(laid.height)
            let slot = document.heights.height(shown.index)
            if abs(slot - height) > 0.01 {
                fault(slot < height ? "overlap" : "gap", shown.index,
                      "placed in \(fmt(slot)) pt, drawn \(fmt(height)) pt tall")
            }
            if position + 1 < visible.count, abs(visible[position + 1].y - shown.y - slot) > pixel {
                fault("placement", shown.index, "next block \(fmt(visible[position + 1].y - shown.y)) pt under, its slot \(fmt(slot))")
            }
            // Text past its block: a line's baseline outside 0...height draws over the next block's.
            let baselines = laid.lines.filter { $0.range.length > 0 }.map { Double($0.origin.y) }
            if let low = baselines.min(), let high = baselines.max(), low < -0.5 || high > height + 0.5 {
                fault("overflow", shown.index, "text baselines \(fmt(low))...\(fmt(high)) in a \(fmt(height)) pt block")
            }
            guard let ink = ink(laid) else { continue }
            if let shapes = ink.shapes, shapes.lowerBound < -0.5 || shapes.upperBound > height + 0.5 {
                let extent = "\(fmt(shapes.lowerBound))...\(fmt(shapes.upperBound))"
                fault("spill", shown.index, "rectangles, icons or picture \(extent) in a \(fmt(height)) pt block")
            }
            if let last = lastInk, shown.y + ink.top - last.bottom > room {
                fault("blank", shown.index, "\(fmt(shown.y + ink.top - last.bottom)) pt with nothing drawn over it")
            }
            lastInk = (shown.y + ink.bottom, shown.index)
        }
        if viewport.followsBottom, document.totalHeight >= viewport.height, let last = visible.last {
            let foot = last.y + document.heights.height(last.index)
            if foot < viewport.height - pixel { fault("foot", last.index, "blocks end \(fmt(viewport.height - foot)) pt above the viewport's foot") }
            if viewport.offset < viewport.maxOffset - 0.5 {
                fault("foot", last.index, "following the bottom at \(fmt(viewport.offset)) of \(fmt(viewport.maxOffset))")
            }
        }
        return out
    }

    /// The vertical extent of what a block draws, and of its shapes alone (nil: it draws none).
    struct Ink {
        var top: Double
        var bottom: Double
        var shapes: ClosedRange<Double>?
    }

    /// What `laid` draws (its text lines, rectangles, icons and picture); nil when it draws nothing.
    static func ink(_ laid: LaidBlock) -> Ink? {
        var top = Double.infinity
        var bottom = -Double.infinity
        func take(_ low: Double, _ high: Double) {
            top = min(top, low)
            bottom = max(bottom, high)
        }
        for rect in laid.rects where rect.rect.height > 0 && rect.rect.width > 0 {
            take(Double(rect.rect.minY), Double(rect.rect.maxY))
        }
        for icon in laid.icons { take(Double(icon.rect.minY), Double(icon.rect.maxY)) }
        if let frame = laid.imageFrame { take(Double(frame.minY), Double(frame.maxY)) }
        var shapes: ClosedRange<Double>?
        if top <= bottom { shapes = top...bottom }
        for line in laid.lines where line.range.length > 0 { take(Double(line.top), Double(line.bottom)) }
        if top > bottom, !laid.glyphs.isEmpty { take(0, Double(laid.height)) }
        guard top <= bottom else { return nil }
        return Ink(top: top, bottom: bottom, shapes: shapes)
    }

    static func fmt(_ value: Double) -> String { String(format: "%.1f", value) }
}

/// The committed fixtures (a chat shaped as the one Aziz's build broke on, the shrunk failures) and the chat
/// simulator's scenarios, streamed and as one page.
@Suite("Metal transcript against React: fixtures")
struct AgentPaneMetalDiffFixtureTests {
    @Test(.timeLimit(.minutes(3)), arguments: 0..<4)
    func metalDrawsWhatReactDraws(shard: Int) async throws {
        let run = try await MetalDiff.run(["--fixtures", "--shard", "\(shard)/4"])
        #expect(run.status == 0, "\(run.report)")
    }
}

/// Seeded adversarial chats, a quarter of the run's seeds per suite (each suite is its own process and budget).
@Suite("Metal transcript against React: seeds A")
struct AgentPaneMetalDiffSeedTestsA {
    @Test(.timeLimit(.minutes(3)), arguments: 0..<4)
    func metalDrawsWhatReactDraws(shard: Int) async throws {
        let run = try await MetalDiff.run(["--seeds", "\(shard * 20)..<\(shard * 20 + 20)"])
        #expect(run.status == 0, "\(run.report)")
    }
}

@Suite("Metal transcript against React: seeds B")
struct AgentPaneMetalDiffSeedTestsB {
    @Test(.timeLimit(.minutes(3)), arguments: 0..<4)
    func metalDrawsWhatReactDraws(shard: Int) async throws {
        let run = try await MetalDiff.run(["--seeds", "\(80 + shard * 20)..<\(80 + shard * 20 + 20)"])
        #expect(run.status == 0, "\(run.report)")
    }
}

@Suite("Metal transcript against React: seeds C")
struct AgentPaneMetalDiffSeedTestsC {
    @Test(.timeLimit(.minutes(3)), arguments: 0..<4)
    func metalDrawsWhatReactDraws(shard: Int) async throws {
        let run = try await MetalDiff.run(["--seeds", "\(160 + shard * 20)..<\(160 + shard * 20 + 20)"])
        #expect(run.status == 0, "\(run.report)")
    }
}

@Suite("Metal transcript against React: seeds D")
struct AgentPaneMetalDiffSeedTestsD {
    @Test(.timeLimit(.minutes(3)), arguments: 0..<4)
    func metalDrawsWhatReactDraws(shard: Int) async throws {
        let run = try await MetalDiff.run(["--seeds", "\(240 + shard * 20)..<\(240 + shard * 20 + 20)"])
        #expect(run.status == 0, "\(run.report)")
    }
}

/// The stretched chats (`streams.ts` `stretched`, seeds 1000 on): equations arriving late in a streamed paragraph and some the
/// page cannot typeset, prompts with inline code and a table, the look changing mid-reply, the list lost while asks are open.
@Suite("Metal transcript against React: stretched seeds")
struct AgentPaneMetalDiffStretchTests {
    @Test(.timeLimit(.minutes(3)), arguments: 0..<4)
    func metalDrawsWhatReactDraws(shard: Int) async throws {
        let run = try await MetalDiff.run(["--seeds", "\(1000 + shard * 20)..<\(1000 + shard * 20 + 20)", "--owner", "\(shard)/4"])
        #expect(run.status == 0, "\(run.report)")
    }
}
