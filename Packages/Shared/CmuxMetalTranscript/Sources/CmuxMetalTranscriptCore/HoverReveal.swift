import Foundation

/// What the pointer brings out (a row's buttons, a card's corner ones), and how much of it shows. It comes at once, or over a
/// step where the page fades it. Once the pointer left, it stays a moment, so slipping off it on the way to a button loses
/// nothing, and then goes; the pointer on something else of the transcript ends the wait, so two rows are never up together
/// (desktop.css `--cmux-hover-grace`, conversation.css `--cv-actions-in` and `--cv-actions-out`).
public struct HoverReveal {
    /// One thing brought out: a whole row, or a card in it by the first of its blocks, from the row's first; or the words a button of
    /// that block swaps (``PlacedControl/swaps``).
    public struct Place: Equatable, Sendable {
        public var id: String
        public var card: Int?
        public var swaps = false
        /// Where its row was: another edit may have moved it since.
        var item: Int
        var count: Int
        var fades: Bool

        /// The page takes it for the same one wherever it moved.
        public static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.card == b.card && a.swaps == b.swaps }
    }

    private struct Shown {
        var place: Place
        /// How much of it showed at `at`, from when on it comes or goes.
        var ink: Double, at: Double, comes: Bool
    }

    static let grace = 0.2, comes = 0.12, goes = 0.08
    private var shown: [Shown] = []
    /// Nothing fades (Reduce Motion): it is there or not.
    public var still = false

    public init() {}

    /// The pointer brings out `places` now. `elsewhere`: it is on the transcript.
    public mutating func point(on places: [Place], elsewhere: Bool, now: Double) {
        shown = shown.filter { $0.comes || ink($0, now) > 0 }
        for index in shown.indices {
            let one = shown[index]
            if let place = places.first(where: { $0 == one.place }) {
                shown[index].place = place
                if !one.comes { (shown[index].ink, shown[index].at, shown[index].comes) = (ink(one, now), now, true) }
            } else if one.comes {
                (shown[index].ink, shown[index].at, shown[index].comes) = (ink(one, now), now + (elsewhere ? 0 : Self.grace), false)
            } else if elsewhere, one.at > now {
                shown[index].at = now
            }
        }
        for place in places where !shown.contains(where: { $0.place == place }) {
            shown.append(Shown(place: place, ink: place.fades && !still ? 0 : 1, at: now, comes: true))
        }
    }

    /// Whether it draws otherwise a moment from now with the pointer where it is.
    public func isMoving(_ now: Double) -> Bool {
        shown.contains { $0.comes ? ink($0, now) < 1 : ink($0, now) > 0 }
    }

    /// What shows now and how much of it, by the blocks `blocks` finds for it (nil: its row is gone).
    public func inks(_ now: Double, cards: Bool, swaps: Bool = false, _ blocks: (Place) -> Range<Int>?) -> [(blocks: Range<Int>, ink: Float)] {
        shown.compactMap { one in
            let ink = ink(one, now)
            guard (one.place.card != nil) == cards, one.place.swaps == swaps, ink > 0 else { return nil }
            return blocks(one.place).map { ($0, Float(ink)) }
        }
    }

    private func ink(_ one: Shown, _ now: Double) -> Double {
        let end = one.comes ? 1.0 : 0
        guard now >= one.at else { return one.ink }
        guard one.place.fades, !still else { return end }
        return one.ink + (end - one.ink) * Self.eased((now - one.at) / (one.comes ? Self.comes : Self.goes))
    }

    /// CSS `ease-out`, or another `cubic-bezier`, at `time` of its way.
    public static func eased(_ time: Double, _ x1: Double = 0, _ y1: Double = 0, _ x2: Double = 0.58, _ y2: Double = 1) -> Double {
        guard time > 0 else { return 0 }
        guard time < 1 else { return 1 }
        func at(_ step: Double, _ one: Double, _ two: Double) -> Double {
            let rest = 1 - step
            return step * (3 * rest * (rest * one + step * two) + step * step)
        }
        var low = 0.0, high = 1.0
        for _ in 0..<20 {
            let middle = (low + high) / 2
            if at(middle, x1, x2) < time { low = middle } else { high = middle }
        }
        return at(low, y1, y2)
    }
}

extension TranscriptDocument {
    /// Row `item`, for what the pointer on it brings out.
    public func place(ofItem item: Int) -> HoverReveal.Place {
        HoverReveal.Place(id: items[item].id, item: item, count: itemRange(ofItem: item).count, fades: presenter.fades(items[item]))
    }

    /// The card whose lines `blocks` are.
    public func place(ofCard blocks: Range<Int>) -> HoverReveal.Place {
        let item = Int(self.blocks[blocks.lowerBound].item)
        return HoverReveal.Place(id: items[item].id, card: blocks.lowerBound - firstBlock(ofItem: item), item: item, count: blocks.count, fades: true)
    }

    /// The words the button under the pointer swaps, which are in its block, `block`.
    public func place(ofSwapIn block: Int) -> HoverReveal.Place {
        var place = place(ofCard: block..<(block + 1))
        place.swaps = true
        return place
    }

    /// Where `place` is now; nil: its row is gone, or no longer as long as it was.
    public func blocks(of place: HoverReveal.Place) -> Range<Int>? {
        let item = items.indices.contains(place.item) && items[place.item].id == place.id ? place.item : items.firstIndex { $0.id == place.id }
        guard let row = item.map(itemRange(ofItem:)) else { return nil }
        guard let card = place.card else { return row }
        return card + place.count <= row.count ? (row.lowerBound + card)..<(row.lowerBound + card + place.count) : nil
    }
}

/// What a row offers while the pointer is on it: its buttons, and when it was sent.
public struct RowOffer: Equatable, Sendable {
    public struct Button: Equatable, Sendable {
        public var id: String
        public var icon: String
        public var label: String
        /// Set now (a bookmark, a pin): the filled drawing.
        public var isOn: Bool
        /// Shown dimmed, and not to be pressed.
        public var isOff: Bool
        /// What its tooltip says when that is not `label` (why it cannot be pressed), and what VoiceOver says of it when asked for more.
        public var tip: String, help: String

        public init(id: String, icon: String, label: String, isOn: Bool = false, isOff: Bool = false, tip: String = "", help: String = "") {
            self.id = id; self.icon = icon; self.label = label; self.isOn = isOn; self.isOff = isOff; self.tip = tip; self.help = help
        }
    }

    /// Where its line stands.
    public enum Place: Equatable, Sendable {
        /// In the row's own.
        case line
        /// In the gap under the row, this far from the row's end: it takes no room.
        case under(Double)
        /// Beside a prompt's bubble, whose gap has no room for it.
        case beside
    }

    public var buttons: [Button]
    /// ms since 1970.
    public var at: Double?
    public var place: Place
    /// The words its line ends in, another row's (a waiting prompt's Send now): the buttons are before them.
    public var before: String

    public init(_ buttons: [Button], at: Double? = nil, place: Place = .line, before: String = "") {
        self.buttons = buttons; self.at = at; self.place = place; self.before = before
    }
}
