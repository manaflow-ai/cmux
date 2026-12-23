import Foundation

/// The reader's place as an item and a distance into it, in laid-out heights. A place read or set over blocks that only
/// have estimated heights moves once they are laid out: a chat reopened on its kept place drew one spot first and another
/// when the window settled (verify on 5f1bf72: 129 px down between the first frame and 6 s later).
extension TranscriptViewport {
    /// How many blocks a place lays out at once, at most: a longer reach (deep into a huge message) keeps its estimates,
    /// so opening a chat never waits on a whole document.
    static let placeReach = 400

    /// Puts the view's top `within` points into item `item`, its blocks from there to the view's foot laid out first, so the
    /// next frame shows that spot and the same call at another height shows it again. Not following the bottom after.
    public func setTop(item: Int, within: Double) {
        followsBottom = false
        guard document.items.indices.contains(item), !document.itemRange(ofItem: item).isEmpty else { return }
        let first = document.firstBlock(ofItem: item)
        layOut(from: first, to: document.top(of: first) + within + height, most: Self.placeReach)
        setOffset(document.top(of: first) + within, byReader: false)
    }

    /// How far the view's top is below the top of item `item`, which is at or above it. The blocks between are laid out first
    /// (the rows on screen stay where they are), unless `estimated`: then it is as good as their heights are now.
    public func depth(below item: Int, estimated: Bool = false) -> Double {
        let first = document.firstBlock(ofItem: item), top = anchorBlock
        if !estimated, first < top, top - first <= Self.placeReach {
            for index in first..<top where !document.isLaidOut(index) {
                applyHeightChange(block: index, delta: document.laidBlock(index).heightDelta, anchor: top)
            }
        }
        return offset - document.top(of: first)
    }

    /// Runs `edit`, the reader's own (a disclosure they pressed on item `id`), keeping that item's row where it was on
    /// screen, as a web page keeps the row a reader clicks: what opens under it grows down, and the view follows the
    /// bottom after only if it is still there (verify 558bb23: a fold opened at the bottom moved its row up 64-130).
    /// Closed at the end, what went pulls the rows above down and the view stays at the bottom (React's bottom stack).
    ///
    /// A control at the item's foot (``TranscriptPresenter/foot(of:under:context:)``) keeps its own place instead once the top
    /// of the transcript row, which starts with item `row`, is out of view: held by a top nobody sees, a long prompt closed
    /// from its Show less went up past the view and took the button with it (React's `foldHoldTarget`, `holdBlock`). A prompt's
    /// keeps its place always, so its bubble grows up from it: what the page does (measured on 5df53f70 with a real press, Metal on
    /// and off), though PromptText.tsx says it holds the bubble's top.
    public func keeping(itemID id: String?, inRowOf row: String? = nil, _ edit: () -> Void) {
        let index = { (id: String) in self.document.items.firstIndex { $0.id == id } }
        guard let id, let item = index(id) else { edit(); return }
        let top = document.top(of: document.firstBlock(ofItem: item)), screen = top - offset
        let control = pressed?.item == id ? pressed?.action : nil
        pressed = nil
        var foot: Double?
        if let control, let room = document.foot(ofItem: item, under: control) {
            // A press where the last one left the view undoes it: it holds what that one did, so the pair never drifts.
            let undoes = held.map { $0.item == id && abs(screen + $0.within) <= 1 } == true
            let start = row.flatMap(index).map { document.top(of: document.firstBlock(ofItem: $0)) } ?? top
            if document.items[item].role == .user || (undoes ? held?.foot == true : start + room < offset - 0.5) { foot = bottom(ofItem: item) - offset }
        }
        edit()
        guard let now = index(id) else { return }
        let after = document.firstBlock(ofItem: now)
        if let foot {
            land { self.bottom(ofItem: now) - foot }
        } else {
            // A file in a stack keeps its place there: its name may be held at the stack's top.
            if let box = document.heights.innermostBox(of: after), box.rule.pins != nil {
                document.holdInBox(after, at: screen - (box.top - offset))
            }
            // Whether the view is still at the bottom is read off laid-out heights, not estimates: from the row to just
            // past the view's foot, what the next frame draws anyway. A replaced row's estimate can be far under its
            // height (the chat's last footer, which holds the pane's bottom room), so opening the last turn's fold at the
            // end read as still at the bottom, and the next frame's layout pinned the row 41 up (verify 627660d).
            let top = document.top(of: after) - screen
            layOut(from: after, to: top + height + bottomSlack)
            setOffset(top, byReader: true)
        }
        held = control == nil ? nil : (id, foot != nil, offset - document.top(of: after))
    }

    /// Where item `item` ends in the page.
    func bottom(ofItem item: Int) -> Double {
        let end = document.itemRange(ofItem: item).upperBound
        return end < document.blockCount ? document.top(of: end) : document.totalHeight
    }

    /// Puts the view's top where `place` says, with what shows there laid out: `place` is read again as the heights over it
    /// come in.
    func land(_ place: () -> Double) {
        var top = place()
        for _ in 0..<4 {
            layOut(from: document.heights.block(at: max(0, top)).index, to: top + height + bottomSlack, most: Self.placeReach)
            let now = place()
            if abs(now - top) < 0.5 { break }
            top = now
        }
        setOffset(top, byReader: true)
    }
}

/// How the view goes to a row that is near: over a step's glide, or a jump's.
public enum RowRide: String, Sendable { case step, jump }

/// Where a view of the transcript is, for a host with another view of the same rows: its top is `within` points under where the
/// first row of an empty page would have it over `row` (less than nothing: over that).
public struct RowPlace: Equatable, Sendable {
    public var row: String
    public var within: Double
}

extension TranscriptViewport {
    /// The place by the host's rows: `row` names the one an item is of, or a part of. By the first that begins in view, which stays
    /// put when what is over it turns out taller there; inside one longer than the view, by that.
    public func place(_ row: (String) -> String?) -> RowPlace? {
        let items = document.items, room = document.presenter.pageHead
        func begins(_ item: Int) -> Bool { item == 0 || row(items[item - 1].id) != row(items[item].id) }
        func place(_ item: Int, _ id: String) -> RowPlace { RowPlace(row: id, within: offset + room - document.head(ofItem: item)) }
        var first: Int?, last = -1
        for block in lastFrameVisible where block.index < document.blockCount && block.y + Double(block.block.height) > 0 {
            let item = Int(document.blocks[block.index].item)
            guard item != last else { continue }
            last = item
            guard let id = row(items[item].id) else { continue }
            first = first ?? item
            let top = document.head(ofItem: item) - offset
            if top >= 0, top < height, begins(item) { return place(item, id) }
        }
        guard var item = first, let id = row(items[item].id) else { return nil }
        while !begins(item) { item -= 1 }
        return place(item, id)
    }
}
