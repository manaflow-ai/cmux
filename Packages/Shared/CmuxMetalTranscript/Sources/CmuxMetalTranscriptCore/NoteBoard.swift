import CoreGraphics
import Foundation

/// What of a transcript's comments the pointer can be on.
public enum NoteTarget: Equatable, Sendable {
    /// The button on words just selected.
    case button
    /// The mark of a comment, by its id.
    case mark(String)
}

/// A transcript's comments as its frames draw them: a mark beside each one's words, what it says while the pointer is on that, the
/// button on words just selected, and the words that are washed.
public final class NoteBoard {
    /// One thing drawn, where it is in the viewport.
    public struct Shown {
        /// Nil: a preview, which is no target.
        public var target: NoteTarget?
        public var frame: CGRect
        public var card: NoteCard
    }

    private let viewport: TranscriptViewport
    private var document: TranscriptDocument { viewport.document }
    public private(set) var notes: [TranscriptNote] = []
    private var byItem: [String: [Int]] = [:]
    /// The words of the button on a selection; none: there is no button.
    public private(set) var button = ""
    /// Where each comment's words are; nil: its item does not have them.
    private var known: [String: TranscriptSelection?] = [:]
    /// The words selected last, and whether their button stands under them, which it keeps to while the reader scrolls.
    private var offered: (selection: TranscriptSelection, words: NotableWords?, isUnder: Bool?, isStale: Bool)?
    private var flash: (items: [String], words: Range<Int>, ends: Double)?

    /// What the last frame drew, the last one over the others.
    public private(set) var shown: [Shown] = []
    /// The words washed in it.
    public private(set) var washed: [TranscriptSelection] = []
    /// The place of the open comment's words in it, and of its mark's middle; nil: they are not on screen.
    public private(set) var open: (id: String, place: NotedPlace, mark: CGPoint)?

    public init(viewport: TranscriptViewport) { self.viewport = viewport }

    // MARK: What there is

    /// Takes the comments there are now, and the words of the button. Returns whether anything is to be drawn again.
    @discardableResult
    public func set(_ notes: [TranscriptNote], button: String) -> Bool {
        guard notes != self.notes || button != self.button else { return false }
        self.notes = notes
        self.button = button
        byItem = notes.indices.reduce(into: [:]) { found, index in for item in notes[index].items { found[item, default: []].append(index) } }
        known.removeAll(keepingCapacity: true)
        growth = growth.filter { id, _ in notes.contains { $0.id == id } }
        for note in notes { grow(note.id) }
        if case .mark(let id) = hovered, !notes.contains(where: { $0.id == id }) { hovered = nil }
        return true
    }

    /// The document changed: blocks are at other indices, or have other words.
    public func forget() {
        known.removeAll(keepingCapacity: true)
        offered?.isStale = true
    }

    /// Washes units `words` of the item with one of the names `items` until `ends`, on the clock ``frame(_:rests:width:now:)`` reads.
    public func flash(_ words: Range<Int>, inItem items: [String], until ends: Double) { flash = (items, words, ends) }

    /// The words of `selection` the button is for.
    public func offers(_ selection: TranscriptSelection?) -> NotableWords? {
        guard let selection, !selection.isEmpty, !button.isEmpty else { return nil }
        if let offered, offered.selection == selection, !offered.isStale { return offered.words }
        // The side it stands on stays when only the document changed.
        let words = document.notable(selection), isUnder = offered?.selection == selection ? offered?.isUnder : nil
        offered = (selection, words, isUnder, false)
        return words
    }

    // MARK: Under the pointer

    /// What the pointer is on: the topmost of what the last frame drew.
    public func target(at point: CGPoint) -> NoteTarget? { shown.last { $0.target != nil && $0.frame.contains(point) }?.target }

    public var hovered: NoteTarget? {
        didSet {
            guard hovered != oldValue else { return }
            for case .mark(let id)? in [oldValue, hovered] { grow(id) }
        }
    }
    /// A mark grows over a step (annotations.css `.cv-annotation-marker__bubble`), or at once.
    public var still = false
    /// By comment: how far its mark was grown when it last turned, and to what it goes from there. `at`: the first frame since; nil:
    /// there was none yet.
    private var growth: [String: (from: CGFloat, to: CGFloat, at: Double?)] = [:]
    static let step = 0.12
    /// The time of the last frame.
    private var now = 0.0

    private func grow(_ id: String) {
        let to: CGFloat = hovered == .mark(id) || notes.contains { $0.id == id && $0.isOpen } ? 1 : 0
        guard growth[id]?.to ?? 0 != to else { return }
        growth[id] = (grown(id, now), to, nil)
    }

    private func grown(_ id: String, _ now: Double) -> CGFloat {
        guard let one = growth[id] else { return 0 }
        guard !still else { return one.to }
        return one.from + (one.to - one.from) * CGFloat(HoverReveal.eased((now - (one.at ?? now)) / Self.step, 0.23, 1, 0.32, 1))
    }

    /// Whether the next frame draws otherwise with nothing else changed.
    public var isMoving: Bool { flash != nil || !still && growth.values.contains { $0.from != $0.to && now < ($0.at ?? now) + Self.step } }

    // MARK: A frame

    /// Places everything among the blocks a frame draws, `screen`, in a view `width` wide. `rests`: the selection, unless the
    /// reader is still at it.
    public func frame(_ screen: [TranscriptViewport.VisibleBlock], rests: TranscriptSelection?, width: CGFloat, now: Double) {
        for (id, one) in growth where one.at == nil { growth[id] = (one.from, one.to, now) }
        self.now = now
        shown.removeAll(keepingCapacity: true)
        washed.removeAll(keepingCapacity: true)
        open = nil
        if let flash, now >= flash.ends { self.flash = nil }
        if let flash, let item = document.items.firstIndex(where: { flash.items.contains($0.id) }), let words = document.selection(of: flash.words, ofItem: item) {
            washed.append(words)
        }
        let context = document.context
        placeMarks(screen, width: width, context: context)
        guard let words = offers(rests), let place = viewport.place(of: words.selection, on: screen),
              let card = document.presenter.drawn(.button(button, hovered: hovered == .button), context: context) else { return }
        let isUnder = offered?.isUnder ?? NotePlaces.isUnder(place.box)
        offered?.isUnder = isUnder
        shown.append(Shown(target: .button, frame: CGRect(origin: NotePlaces.button(place.box, size: card.size, width: width, under: isUnder), size: card.size), card: card))
    }

    private func placeMarks(_ screen: [TranscriptViewport.VisibleBlock], width: CGFloat, context: BlockLayoutContext) {
        guard !notes.isEmpty else { return }
        var item = -1, found: [(note: Int, place: NotedPlace)] = []
        for block in screen {
            let next = Int(document.blocks[block.index].item)
            guard next != item else { continue }
            item = next
            for index in byItem[document.items[item].id] ?? [] {
                guard let selection = words(of: notes[index], in: item), let place = viewport.place(of: selection, on: screen) else { continue }
                found.append((index, place))
                if notes[index].isOpen { washed.append(selection) }
            }
        }
        // As the page has them: by the draft, which two marks on one spot go by.
        found.sort { $0.note < $1.note }
        let marks = NotePlaces.spread(found.map { $0.place.mark(width: width) }, width: width)
        for ((index, place), middle) in zip(found, marks) {
            let note = notes[index]
            if note.isOpen { open = (note.id, place, middle) }
            guard let card = document.presenter.drawn(.mark(note.number, grown: grown(note.id, now)), context: context) else { continue }
            let frame = CGRect(x: middle.x - NotePlaces.half, y: middle.y - NotePlaces.half, width: NotePlaces.mark, height: NotePlaces.mark)
            shown.append(Shown(target: .mark(note.id), frame: frame, card: card))
            guard hovered == .mark(note.id), !note.isOpen, let comment = note.comment, !comment.isEmpty,
                  let preview = document.presenter.drawn(.preview(comment), context: context) else { continue }
            shown.append(Shown(target: nil, frame: CGRect(origin: NotePlaces.preview(middle, size: preview.size, width: width), size: preview.size), card: preview))
        }
    }

    private func words(of note: TranscriptNote, in item: Int) -> TranscriptSelection? {
        if let place = known[note.id] { return place }
        let place = document.selection(of: note.words, ofItem: item)
        known[note.id] = .some(place)
        return place
    }
}
