import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextCompat
import CmuxNextWakeups
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The colours the page read for code (`AgentPaneMetalPageBatch.Ink`): the ones its own cards show, from its grammars. Kept by
/// the code itself, as many as the page keeps, so a row sent again, a chat opened again and the same code elsewhere have
/// theirs at once.
nonisolated final class AgentPaneMetalPageInks: Sendable {
    private struct State {
        var kept: [Int: CodeInk] = [:]
        /// The keys, the one kept longest first.
        var order: [Int] = []
    }

    static let most = 512
    // concurrency-allow: colours by their code's hash; no I/O under it.
    private let state = Mutex(State())

    init() {}

    func clear() { state.withLock { $0 = State() } }

    // MARK: The page's answers

    /// Keeps `answer`, read from row `row`; nil when the row's code changed on the way.
    func take(_ answer: AgentPaneMetalPageBatch.Ink, for row: AgentPaneMetalPageRow) -> CodeInk? {
        let key: Int, ink: CodeInk?
        if let (tag, words, patch) = Self.patch(row, at: answer.at) {
            guard words.utf16.count == answer.n else { return nil }
            var lines: [Range<Int>] = []
            patch.withUnsafeBufferPointer { text in
                PatchLine.read(text) { range, line in
                    if line.kind == .code { lines.append(range) }
                    return true
                }
            }
            (key, ink) = (Self.key(tag, patch[...]), CodeInk(answer.runs, lines: lines, after: 1, of: patch))
        } else {
            guard let rich = row.md?.rich, let leaf = rich.leaves.first(where: { $0.code?.place == answer.at }), let card = leaf.code else { return nil }
            let text = Array(rich.text[leaf.start..<leaf.end])
            guard String(decoding: text, as: UTF8.self).utf16.count == answer.n else { return nil }
            var lines: [Range<Int>] = [], start = 0
            for end in text.indices where text[end] == UInt8(ascii: "\n") { lines.append(start..<end); start = end + 1 }
            lines.append(start..<text.count)
            (key, ink) = (Self.key(card.tag, text[...]), CodeInk(answer.runs, lines: lines, of: text))
        }
        guard let ink else { return nil }
        state.withLock { state in
            if state.kept.updateValue(ink, forKey: key) == nil { state.order.append(key) }
            if state.order.count > Self.most { state.kept[state.order.removeFirst()] = nil }
        }
        return ink
    }

    /// The patch row `row` draws and the page's words of it: an edit's, or a read's lines, which the page has as a block at `at`.
    private static func patch(_ row: AgentPaneMetalPageRow, at: String) -> (tag: String, words: String, patch: [UInt8])? {
        if at.isEmpty { return row.k == .diff ? row.text.map { ("", $0, AgentPaneMetalPageItem.patch($0)) } : nil }
        guard row.k == .found, case .peek(let peek)? = row.md?.blocks.first else { return nil }
        return (peek.path, peek.code, Array(AgentPaneMetalPageItem.patch(of: peek).text.utf8))
    }

    /// A read's lines name no file themselves, so its path is part of what they are kept by.
    private static func tag(_ item: TranscriptItem) -> String {
        MacAgentPanePresenter.editFlags(item).contains("r") ? MacAgentPanePresenter.editPath(item) : ""
    }

    // MARK: What has them

    /// `item` with the colours kept for its code.
    func coloured(_ item: TranscriptItem) -> TranscriptItem {
        guard item.kind == .diff || item.leaves != nil, holdsAny else { return item }
        var item = item
        if item.kind == .diff { item.ink = kept(Self.tag(item), item.text[...]) } else if var leaves = item.leaves, colour(&leaves, item.text) { item.leaves = leaves }
        return item
    }

    func coloured(_ text: RichText) -> RichText {
        guard holdsAny else { return text }
        var text = text
        colour(&text.leaves, text.text)
        return text
    }

    private var holdsAny: Bool { state.withLock { !$0.kept.isEmpty } }

    /// Whether any card had some.
    @discardableResult
    private func colour(_ leaves: inout [RichLeaf], _ text: [UInt8]) -> Bool {
        var any = false
        for index in leaves.indices {
            guard var card = leaves[index].code, !card.plain, let ink = kept(card.tag, text[leaves[index].start..<leaves[index].end]) else { continue }
            card.ink = ink
            leaves[index].kind = .code(card)
            any = true
        }
        return any
    }

    private func kept(_ tag: String, _ code: ArraySlice<UInt8>) -> CodeInk? {
        guard !code.isEmpty else { return nil }
        let key = Self.key(tag, code)
        return state.withLock { $0.kept[key] }
    }

    /// `tag`: the fence's, or a read's path; none for a patch, which names its file.
    private static func key(_ tag: String, _ code: ArraySlice<UInt8>) -> Int {
        var hasher = Hasher()
        hasher.combine(tag)
        code.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }
}

/// What the page reads for the rows within a screen of the reader, asked for the nearest first: the colours of code (webviews
/// metalRows, `{ink}`), equations (`{math}`). Each ask takes the place of the last one, which the page drops what it had not
/// begun of, so what is scrolled past quickly is not read.
@MainActor
final class AgentPaneMetalPageAsk<Place: Hashable> {
    /// What the last ask had. Code whose answer came for words it no longer has waits for its next change, by its length.
    private var asked: Set<Place> = []
    /// Where the reader was, and how many of the page's changes were drawn, when it was last looked for.
    private var looked: (offset: Double, height: Double, changes: Int)?
    private var time = -Double.infinity
    /// The least time between two looks while the reader scrolls, seconds.
    private let every = 0.08
    private let again: DemandTimer
    /// What is wanted near the reader, by the distance of its block from the middle of the view.
    private let wanted: @MainActor (TranscriptViewport, ClosedRange<Int>, _ middle: Int) -> [Place]
    private let look: () -> Void

    /// `look`: looks again (``next(_:changes:)``), after a frame that came too soon and may be the scroll's last.
    init(_ owner: String, _ wanted: @escaping @MainActor (TranscriptViewport, ClosedRange<Int>, Int) -> [Place], look: @escaping () -> Void) {
        again = DemandTimer(owner: owner)
        self.wanted = wanted
        self.look = look
    }

    nonisolated deinit {}

    /// Another list of the page's: what it was asked for in the last one is not coming.
    func restart() { (asked, looked) = ([], nil) }

    /// After a frame: what to ask for now, if anything.
    func next(_ viewport: TranscriptViewport, changes: Int) -> [Place]? {
        let place = (offset: viewport.offset, height: viewport.document.totalHeight, changes: changes)
        guard looked.map({ $0 != place }) ?? true else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - time >= every else {
            again.scheduleIfIdle(after: .milliseconds(80)) { @MainActor [weak self] in self?.look() }
            return nil
        }
        (looked, time) = (place, now)
        let document = viewport.document
        guard document.blockCount > 0 else { return nil }
        func block(_ offset: Double) -> Int { document.heights.block(at: min(max(0, offset), max(0, document.totalHeight - 1))).index }
        let first = block(viewport.offset - viewport.height), last = block(viewport.offset + 2 * viewport.height)
        let found = wanted(viewport, first ... max(first, last), block(viewport.offset + viewport.height / 2))
        guard !found.allSatisfy(asked.contains) else { return nil }
        asked = Set(found)
        return found
    }
}

/// Code of the page's rows with no colours yet.
@MainActor
enum AgentPaneMetalPageInkless {
    /// A card (its place in its message) or a patch (""), and how long it is.
    struct Place: Hashable { var id: String, at: String, length: Int }

    /// What of it is in blocks `near`, the nearest to `middle` first.
    static func places(_ viewport: TranscriptViewport, _ near: ClosedRange<Int>, _ middle: Int) -> [Place] {
        let document = viewport.document
        var out: [(place: Place, away: Int)] = [], card: (item: Int32, leaf: Int32) = (-1, -1), wants = false
        for index in near {
            let line = document.blocks[index]
            guard line.kind == .codeLine || line.kind == .diffLine else { continue }
            let leaf = line.kind == .codeLine ? line.extra : 0
            if card != (line.item, leaf) {
                card = (line.item, leaf)
                let place = uncoloured(line, in: document.items[Int(line.item)])
                wants = place != nil
                if let place { out.append((place, abs(index - middle))) }
            } else if wants {
                out[out.count - 1].away = min(out[out.count - 1].away, abs(index - middle))
            }
        }
        return out.sorted { $0.away < $1.away }.map(\.place)
    }

    private static func uncoloured(_ line: Block, in item: TranscriptItem) -> Place? {
        if line.kind == .diffLine {
            guard item.ink == nil, !item.text.isEmpty else { return nil }
            // A read's lines are a block of the page's row (`peek`), an edit's are the row's own.
            return Place(id: item.id, at: MacAgentPanePresenter.editFlags(item).contains("r") ? "0" : "", length: item.text.count)
        }
        guard let leaf = item.leaf(of: line), let card = leaf.code, !card.plain, card.ink == nil else { return nil }
        return Place(id: item.id, at: card.place, length: leaf.end - leaf.start)
    }
}
#endif
