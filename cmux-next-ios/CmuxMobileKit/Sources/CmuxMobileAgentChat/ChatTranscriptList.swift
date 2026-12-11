#if os(iOS)
import CmuxMobileDesign
import CmuxMobileDiff
import CmuxMobileMarkdown
import CmuxMobileModel
import CmuxMobileSupport
import Observation
import OSLog
import SwiftUI
import UIKit

/// The transcript's one-column layout: each row's frame is its gap plus the sum of the
/// heights above it. A row's height is known once its cell measured it, kept per
/// (row id, content revision, disclosures, width, text size), and estimated until then. Visible rows
/// are found by binary search, so a frame costs O(visible rows) and a streamed change
/// re-sums only the rows below the one that grew.
@MainActor
final class ChatTranscriptLayout: UICollectionViewLayout {
    struct Item: Equatable {
        var id: String
        var revision: Int
        var gap: CGFloat
        var estimate: CGFloat
        /// The estimate is the row's real height (a native row's layout).
        var exact = false
        /// What the row's disclosures show (`ChatRowLookup.fold`): not part of its content
        /// revision, but a height measured with them closed is not the height with them open.
        var fold = 0
    }

    private struct Measured {
        var revision: Int
        var fold: Int
        var width: CGFloat
        var height: CGFloat
    }

    /// A row's heights per disclosure state (`Item.fold`): closing a row again takes the
    /// height it was measured at closed, at once, instead of an estimate until a cell
    /// measures it again (a jump below the row, and a wrong height on a busy device).
    private struct RowHeights {
        /// Few states per row (each disclosure open or closed): the newest few are kept.
        static let limit = 4
        private(set) var states: [Measured] = []

        func height(fold: Int) -> Measured? { states.last { $0.fold == fold } }

        mutating func record(_ measured: Measured) {
            states.removeAll { $0.fold == measured.fold }
            states.append(measured)
            if states.count > Self.limit { states.removeFirst(states.count - Self.limit) }
        }
    }

    private(set) var items: [Item] = []
    private var heights: [CGFloat] = []
    private var tops: [CGFloat] = []
    private var index: [String: Int] = [:]
    private var measured: [String: RowHeights] = [:]
    private var dirtyFrom: Int? = 0
    private var width: CGFloat = 0
    /// The collection view's width the column was laid out in (the column is `width`).
    private var boundsWidth: CGFloat = 0
    /// The widest the chat's column draws, with its 20 pt margins inside (Text and Width's
    /// Standard width, as the Mac's chat column); nil fills the screen.
    var columnCap: CGFloat? {
        didSet { if columnCap != oldValue { invalidateLayout() } }
    }
    /// The screen's side safe-area insets over the transcript (physical left and right: iPhone
    /// Duo's vertical bar on one side, 0 on other iPhones): the column keeps between them, each
    /// side its own; the collection view (and its background) still spans the screen.
    var sideInsets = UIEdgeInsets.zero {
        didSet { if sideInsets != oldValue { invalidateLayout() } }
    }
    /// The column's width in a collection view `boundsWidth` wide.
    func columnWidth(in boundsWidth: CGFloat) -> CGFloat {
        let band = max(0, boundsWidth - sideInsets.left - sideInsets.right)
        guard let columnCap else { return band }
        return min(band, columnCap + 40)
    }
    /// The column's width now (rows lay out at it less their margins).
    var columnWidth: CGFloat { columnWidth(in: collectionView?.bounds.width ?? 0) }
    private(set) var contentHeight: CGFloat = 0
    /// The content's height with every change so far counted (rows put in, taken out or measured
    /// since the last pass), for a reader of the offset inside an update: `contentHeight` is as of
    /// the last `prepare`.
    var liveContentHeight: CGFloat {
        prepareIfNeeded()
        return contentHeight
    }
    /// Room kept before the first row and after the last for the turns the list does not hold
    /// (`ChatListLength`): the layout's own spacing, no row and no cell. (0, 0) unless the list
    /// is as long as the whole chat. It moves every row, so it changes only inside a reload,
    /// which holds the reader's rows where they are.
    var room: (before: CGFloat, after: CGFloat) = (0, 0) {
        didSet { if room != oldValue { markDirty(0) } }
    }
    /// The rows' own height, without the room.
    var rowsHeight: CGFloat {
        prepareIfNeeded()
        return max(0, contentHeight - room.before - room.after)
    }
    /// Space under the last row.
    var trailingGap: CGFloat = 24 { didSet { if trailingGap != oldValue { markDirty(max(items.count - 1, 0)) } } }
    /// Whether a cell's measurement of this row can be its height now: false while a disclosure
    /// change that moves this row's disclosures waits for the list's reload (a SwiftUI row reads
    /// its disclosures itself, so its cell may already draw the new state while its layout item is
    /// still the old one's). Other rows' measurements, a streaming answer's growth, are kept.
    var measuresSettle: (Item) -> Bool = { _ in true }
    /// A row's cell, drawing the row as it is now, took another height than the row had (a seed that
    /// was off, an image that loaded): whoever keeps the row's height for later takes the cell's.
    var cellResized: ((String, CGFloat) -> Void)?
    /// While a relayout holds a row for the reader (`ChatTranscriptList.keepingReader`): how far
    /// the offset moves for row `row` resized by `delta` by its own cell, nil when nothing is held.
    /// A row above the held one grows or shrinks upward and a row from it down downward, by their
    /// order in the list: the rule below reads `tops`, which a pass that resizes several rows
    /// leaves as they were before the first (`markDirty`), against an offset already moved for it.
    var relayoutAdjust: ((_ row: Int, _ delta: CGFloat) -> CGFloat?)?
    /// The reader follows the newest row: a row above that changes height does not move
    /// what they see (the controller keeps the bottom in place instead).
    var followsBottom: () -> Bool = { true }
    /// Rows measured by a cell (tests and the rig's log).
    private(set) var measurements = 0

    // MARK: Rows

    /// The rows in order. Heights come from what cells measured for the same revision at
    /// this width; a changed row keeps its last height until its cell measures it again.
    func setItems(_ new: [Item]) {
        var first: Int?
        let common = min(new.count, items.count)
        for row in 0..<common where new[row] != items[row] {
            first = row
            break
        }
        if first == nil, new.count != items.count { first = common }
        guard let first else { return }
        var idsMoved = new.count != items.count
        if !idsMoved {
            for row in first..<new.count where new[row].id != items[row].id {
                idsMoved = true
                break
            }
        }
        let old = items
        items = new
        if heights.count > new.count { heights.removeSubrange(new.count...) }
        heights.reserveCapacity(new.count)
        for row in first..<new.count {
            var height = height(for: new[row])
            // Only the row's disclosures changed: it keeps the height it is laid out at (its cell
            // already draws the new state while it opens on the disclosure's spring) until its cell
            // measures it. Its estimate (a 32 pt line) made the list's reload, a turn after the tap,
            // snap the opening row shut and back. While a fold holds the heights it keeps it even
            // when the new state was measured before, so a second open or close springs too
            // (`layOut` moves it to the measured height inside the spring) instead of snapping.
            if row < old.count, row < heights.count, old[row].id == new[row].id, old[row].revision == new[row].revision,
               old[row].fold != new[row].fold, !new[row].exact,
               holdsHeights || measured[new[row].id]?.height(fold: new[row].fold) == nil {
                // Held although its new state has a height: `layOut` moves it there on the spring,
                // or the hold's end does (a row the spring did not lay out: off screen, native, or
                // changed by something other than a fold toggle while the spring ran).
                if measured[new[row].id]?.height(fold: new[row].fold) != nil { heldStale.insert(new[row].id) }
                height = heights[row]
            }
            if row < heights.count { heights[row] = height } else { heights.append(height) }
        }
        if idsMoved {
            index = Dictionary(new.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        markDirty(first)
    }

    /// `setItems` for rows that differ from the layout's from row `start` on alone (a reload of the
    /// chat's last turn, `ChatTranscriptList.reloadsTail`): the rows before `start` are not read.
    /// It leaves the heights, the places and the index `setItems` leaves for those rows followed by
    /// `tail`. No id in `tail` is one of a row before `start`.
    func setTail(_ tail: [Item], from start: Int) {
        guard start <= items.count, heights.count == items.count else { return setItems(Array(items.prefix(start)) + tail) }
        let old = Array(items[start...])
        var first: Int?
        let common = min(tail.count, old.count)
        for row in 0..<common where tail[row] != old[row] {
            first = row
            break
        }
        if first == nil, tail.count != old.count { first = common }
        guard let first else { return }
        var idsMoved = tail.count != old.count
        if !idsMoved {
            for row in first..<tail.count where tail[row].id != old[row].id {
                idsMoved = true
                break
            }
        }
        items.replaceSubrange((start + first)..., with: tail[first...])
        let count = start + tail.count
        if heights.count > count { heights.removeSubrange(count...) }
        for offset in first..<tail.count {
            let row = start + offset
            let new = tail[offset]
            var height = height(for: new)
            // A row whose disclosures alone changed keeps its laid-out height, as in `setItems`.
            if offset < old.count, row < heights.count, old[offset].id == new.id, old[offset].revision == new.revision,
               old[offset].fold != new.fold, !new.exact,
               holdsHeights || measured[new.id]?.height(fold: new.fold) == nil {
                if measured[new.id]?.height(fold: new.fold) != nil { heldStale.insert(new.id) }
                height = heights[row]
            }
            if row < heights.count { heights[row] = height } else { heights.append(height) }
        }
        if idsMoved {
            for offset in first..<old.count where index[old[offset].id] == start + offset { index[old[offset].id] = nil }
            for offset in first..<tail.count { index[tail[offset].id] = start + offset }
        }
        markDirty(start + first)
    }

    #if DEBUG
    /// The reload check: `setTail`, and what it left that `setItems(full)` would not have (nil: nothing).
    func setTailChecked(_ tail: [Item], from start: Int, full: [Item]) -> String? {
        let before = (items, heights, index, heldStale, dirtyFrom)
        let changesBefore = changes
        setItems(full)
        let want = (items, heights, index, heldStale, dirtyFrom)
        let changed = changes != changesBefore
        (items, heights, index, heldStale, dirtyFrom) = before
        changes = changesBefore
        setTail(tail, from: start)
        if changed != (changes != changesBefore) { return "layoutChanges" }
        if items != want.0 { return "layoutItems" }
        if heights != want.1 { return "layoutHeights" }
        if index != want.2 { return "layoutIndex" }
        if heldStale != want.3 { return "layoutHeld" }
        if dirtyFrom != want.4 { return "layoutDirty" }
        return nil
    }

    /// The rows' heights as laid out (the reload check).
    var heightsForCheck: [CGFloat] { heights }
    #endif

    private func height(for item: Item) -> CGFloat {
        guard !item.exact, let known = measured[item.id]?.height(fold: item.fold) else { return item.estimate }
        return known.width == width || width == 0 ? known.height : item.estimate
    }

    /// Text size changed: every measured height is stale.
    func forgetHeights() {
        measured = [:]
        heights = items.map(\.estimate)
        markDirty(0)
        invalidateLayout()
    }

    func row(of id: String) -> Int? { index[id] }

    /// While set, the rows keep the heights the layout gives them and cells do not size themselves
    /// (`ChatTranscriptList.resizeForFold`: a disclosure change's rows are reloaded at their drawn
    /// heights, then sprung to their measured new ones). A cell sized while its row's height was not
    /// taken still got its new size: it drew at its full new height at once, over rows that stayed
    /// where they were. Cleared when the spring ends; the cells then measure themselves once.
    var holdsHeights = false {
        didSet {
            guard holdsHeights != oldValue else { return }
            if !holdsHeights { releaseHeldStale() }
            invalidateLayout()
        }
    }

    /// Rows `setItems` kept at their laid-out height under the hold although their new state was
    /// measured, and that `layOut` has not moved yet.
    private var heldStale: Set<String> = []

    private func releaseHeldStale() {
        var first: Int?
        for id in heldStale {
            guard let row = index[id], row < items.count, row < heights.count else { continue }
            heights[row] = height(for: items[row])
            first = min(first ?? row, row)
        }
        heldStale = []
        if let first { markDirty(first) }
    }

    /// Lays row `id` out at `height` (a disclosure's spring, `ChatTranscriptList.resizeForFold`,
    /// measured its cell). Kept only as its laid-out height: its cell's next sizing pass records
    /// the measurement for the row's state. Whether the height changed.
    func layOut(_ id: String, at height: CGFloat) -> Bool {
        heldStale.remove(id)
        guard let row = index[id], row < heights.count, abs(heights[row] - height) > 0.25 else { return false }
        heights[row] = height
        markDirty(row)
        return true
    }

    /// A height measured for row `id` off screen, for the state it will be laid out in (the steady
    /// list, `ChatSteadyHeights`): kept as a cell's measurement of that state would be, so the row is
    /// laid out at it and its cell does not measure itself when it shows.
    func seed(_ id: String, revision: Int, fold: Int, height: CGFloat, width: CGFloat) {
        measured[id, default: RowHeights()].record(Measured(revision: revision, fold: fold, width: width, height: height))
        if checksSeeds { seeded.insert(id) }
    }

    /// Rows laid out at a seeded height no cell has measured yet. While `checksSeeds`, such a row's
    /// cell still measures itself the first time it shows: a seed that was off is corrected there
    /// (and counted), instead of the row drawing at a wrong height.
    private var seeded: Set<String> = []
    var checksSeeds = false

    /// Drops heights of rows no longer in the transcript.
    func retainMeasured(_ ids: Set<String>) {
        measured = measured.filter { ids.contains($0.key) }
        if !seeded.isEmpty { seeded.formIntersection(ids) }
    }

    /// The height a cell measured for this row's current revision at this width, if any:
    /// a cell showing it again needs no SwiftUI sizing pass.
    func knownHeight(of id: String) -> (height: CGFloat, width: CGFloat)? {
        guard let row = index[id], row < items.count, let known = measured[id]?.height(fold: items[row].fold),
              known.revision == items[row].revision, !seeded.contains(id) else { return nil }
        return (known.height, known.width)
    }

    /// A row's top (after its gap), in content coordinates.
    func top(of id: String) -> CGFloat? {
        prepareIfNeeded()
        return index[id].flatMap { $0 < tops.count ? tops[$0] : nil }
    }

    /// A row's height as laid out (measured, else estimated).
    func height(of id: String) -> CGFloat? {
        prepareIfNeeded()
        return index[id].flatMap { $0 < heights.count ? heights[$0] : nil }
    }

    /// The first row whose bottom is below `y`, and its top.
    func firstRow(below y: CGFloat) -> (id: String, top: CGFloat)? {
        prepareIfNeeded()
        let row = firstIndex(bottomAfter: y)
        guard row < items.count else { return nil }
        return (items[row].id, tops[row])
    }

    /// Counts every change to what is laid out: a reload that made none leaves the layout as it is.
    private(set) var changes = 0

    private func markDirty(_ row: Int) {
        changes &+= 1
        dirtyFrom = min(dirtyFrom ?? row, row)
    }

    // MARK: Layout

    private func prepareIfNeeded() {
        boundsWidth = collectionView?.bounds.width ?? 0
        let width = columnWidth(in: boundsWidth)
        if width != self.width {
            self.width = width
            heights = items.map(height(for:))
            dirtyFrom = 0
        }
        guard let dirty = dirtyFrom else { return }
        dirtyFrom = nil
        let from = min(dirty, items.count, tops.count)
        if tops.count > items.count { tops.removeSubrange(items.count...) }
        var y: CGFloat = from > 0 && from - 1 < tops.count ? tops[from - 1] + heights[from - 1] : room.before
        for row in from..<items.count {
            y += items[row].gap
            if row < tops.count { tops[row] = y } else { tops.append(y) }
            y += heights[row]
        }
        contentHeight = items.isEmpty ? 0 : y + trailingGap + room.after
    }

    override func prepare() {
        super.prepare()
        prepareIfNeeded()
    }

    /// How far the rows the reader sees move in the update being applied (an older page going in
    /// above them): the offset moves with them inside the update. Moved after it, the list first laid
    /// out the old offset, a screen of the new page's rows, made their cells and let them go again.
    var updateShift: CGFloat = 0 {
        didSet { if updateShift == 0 { shiftGiven = nil } }
    }

    /// `chat.pageShift` at `once` (`chat.landing` at `whole` implies it): the shift is given once in an
    /// update. UIKit asks twice inside one
    /// (`_updateWithItems`), the second time from the first answer, and wrote the offset the shift
    /// further each time. A page as tall as all that was loaded then put the offset, for a moment
    /// inside the update, on the newest row: the rows there were made and sized, and a reader at
    /// rest was taken to be following (`ChatTranscriptController.scrollViewDidScroll`).
    var givesShiftOnce = false
    private var shiftGiven: CGFloat?

    override func targetContentOffset(forProposedContentOffset proposed: CGPoint) -> CGPoint {
        guard updateShift != 0 else { return super.targetContentOffset(forProposedContentOffset: proposed) }
        ChatPerfSignal.count("chat.shiftInUpdate")
        #if DEBUG
        ChatMotionLog.note(String(format: "agent target proposed=%.2f shift=%.2f given=%.2f", proposed.y, updateShift, shiftGiven ?? -1))
        #endif
        if givesShiftOnce {
            if let shiftGiven, abs(proposed.y - shiftGiven) < 0.5 { return proposed }
            shiftGiven = proposed.y + updateShift
        }
        return CGPoint(x: proposed.x, y: proposed.y + updateShift)
    }

    override class var layoutAttributesClass: AnyClass { ChatRowAttributes.self }

    /// The revision and disclosures of row `id` as laid out now (its cell is configured with them).
    func shownState(of id: String) -> ChatRowAttributes.Shown? {
        guard let row = index[id], row < items.count else { return nil }
        return .init(id: id, revision: items[row].revision, fold: items[row].fold)
    }

    override var collectionViewContentSize: CGSize { CGSize(width: boundsWidth, height: contentHeight) }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        newBounds.width != boundsWidth
    }

    private func firstIndex(bottomAfter y: CGFloat) -> Int {
        var low = 0, high = items.count
        while low < high {
            let mid = (low + high) / 2
            if tops[mid] + heights[mid] < y { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The rows between `top` and `bottom` of the content, in order (`ChatTranscriptList.picturesAhead`).
    func ids(from top: CGFloat, to bottom: CGFloat) -> [String] {
        prepareIfNeeded()
        var out: [String] = []
        var row = firstIndex(bottomAfter: top)
        while row < items.count, tops[row] <= bottom {
            out.append(items[row].id)
            row += 1
        }
        return out
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        prepareIfNeeded()
        var out: [UICollectionViewLayoutAttributes] = []
        var row = firstIndex(bottomAfter: rect.minY)
        while row < items.count, tops[row] <= rect.maxY {
            out.append(attributes(row))
            row += 1
        }
        return out
    }

    /// The rows' tops before a disclosure's spring (`ChatTranscriptList.resizeForFold`), around the
    /// visible rect: where a row coming on screen as a body closes starts from.
    var springFrom: [String: CGFloat] = [:]
    /// Rows go in or out on a disclosure's spring (`chat.discloseRows`): a row put in fades in where
    /// it lands, a row taken out fades where it was, and every other row travels from its old place
    /// to its new one, on screen or not.
    var rowsSpring = false
    /// The rows as they were before that change, in order (`keepRowsForSpring`).
    private var springOld: (ids: [String], tops: [CGFloat], heights: [CGFloat]) = ([], [], [])

    /// Before a disclosure's rows go in or out: where every row is now.
    func keepRowsForSpring() {
        prepareIfNeeded()
        springOld = (items.map(\.id), tops, heights)
    }

    func forgetRowsForSpring() {
        springOld = ([], [], [])
    }

    /// A fold spring moves rows off and on screen without changing them. A row pushed off screen
    /// goes to its new place (UIKit left it where it was drawn, fading out: a second copy of the rows
    /// under an opening body), and a row pulled on screen comes from its old one, not faded in.
    override func finalLayoutAttributesForDisappearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard holdsHeights else { return super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath) }
        prepareIfNeeded()
        if rowsSpring {
            // The row's place before the change (`itemIndexPath` is from then).
            let was = itemIndexPath.item
            guard was < springOld.ids.count, was < springOld.tops.count, was < springOld.heights.count, !items.isEmpty else {
                return super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath)
            }
            if let now = index[springOld.ids[was]], now < items.count, now < tops.count { return attributes(now) }
            let end = attributes(0)
            end.frame.origin.y = springOld.tops[was]
            end.frame.size.height = springOld.heights[was]
            end.alpha = 0
            return end
        }
        guard itemIndexPath.item < items.count else { return super.finalLayoutAttributesForDisappearingItem(at: itemIndexPath) }
        return attributes(itemIndexPath.item)
    }

    override func initialLayoutAttributesForAppearingItem(at itemIndexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard holdsHeights, itemIndexPath.item < items.count else { return super.initialLayoutAttributesForAppearingItem(at: itemIndexPath) }
        prepareIfNeeded()
        let start = attributes(itemIndexPath.item)
        if rowsSpring {
            let id = items[itemIndexPath.item].id
            if let was = springOld.ids.firstIndex(of: id), was < springOld.tops.count {
                start.frame.origin.y = springOld.tops[was]
            } else {
                start.alpha = 0
            }
            return start
        }
        if let top = springFrom[items[itemIndexPath.item].id] { start.frame.origin.y = top }
        return start
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        prepareIfNeeded()
        guard indexPath.item < items.count else { return nil }
        return attributes(indexPath.item)
    }

    private func attributes(_ row: Int) -> UICollectionViewLayoutAttributes {
        let attributes = ChatRowAttributes(forCellWith: IndexPath(item: row, section: 0))
        // A capped column sits in the middle of a wider screen (between its side insets).
        let band = max(0, boundsWidth - sideInsets.left - sideInsets.right)
        attributes.frame = CGRect(x: sideInsets.left + ((band - width) / 2).rounded(), y: tops[row], width: width, height: heights[row])
        attributes.held = holdsHeights
        return attributes
    }

    // MARK: Self-sizing

    override func shouldInvalidateLayout(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                         withOriginalAttributes original: UICollectionViewLayoutAttributes) -> Bool {
        let row = preferred.indexPath.item
        guard row < items.count else { return false }
        guard !holdsHeights else { return false }
        let item = items[row]
        // A cell that draws another row: while rows go in above (an older page), a cell on screen
        // is asked for its size under the place it had before, which is another row's now. Taken,
        // its height resized that row, and the row's own cell resized it back a pass later: a page
        // landing under a fling moved the screen by up to 130 pt (the scroll bench, 2026-12-05).
        if let drawn = (preferred as? ChatRowAttributes)?.shown, drawn.id != item.id {
            ChatPerfSignal.count("chat.sizedForOtherRow")
            return false
        }
        measurements += 1
        // Only a measurement of what the row shows now is kept as its height for that state. A
        // cell configured with another state (the layout pass between installing a row's new state
        // and reconfiguring its cell) measured the old state, which was kept for the new one and
        // given to the cell as its known height. While a disclosure change waits for the list's
        // reload, a SwiftUI row may already draw its new state under the old state's item. Either
        // is laid out as drawn, and not kept: the cell's reconfigure, or its content's own change,
        // sizes it again.
        guard let shown = (preferred as? ChatRowAttributes)?.shown, shown.revision == item.revision, shown.fold == item.fold,
              measuresSettle(item) else {
            // The cell still draws the row's last revision, and the row's height for this one is
            // known (a native row's layout, or a height measured off screen): the cell is drawn
            // again in this pass, and taking its old size first resized the row there and back
            // (a tool call ending under a reader following the answer). Its disclosures need not
            // match: a tool group's are one per call, so a call starting changes them with the
            // revision, and the group went in 34 pt short of its live line and grew a frame later.
            if let drawn = (preferred as? ChatRowAttributes)?.shown, drawn.revision != item.revision,
               item.exact || measured[item.id]?.height(fold: item.fold).map({ $0.width == width && $0.revision == item.revision }) == true {
                ChatPerfSignal.count("chat.sizedForOldRevision")
                return false
            }
            return abs(preferred.size.height - heights[row]) > 0.25
        }
        if seeded.remove(item.id) != nil {
            // The first cell to show a seeded row measured it: how far off the seed was.
            let off = abs(preferred.size.height - heights[row])
            ChatPerfSignal.count("chat.seedChecked")
            #if DEBUG
            if item.id.hasPrefix("st-") { ChatPerfSignal.count("chat.seedCheckedSteer") }
            #endif
            if off > 0.5 {
                ChatPerfSignal.count("chat.seedMiss")
                ChatPerfSignal.count("chat.seedMissPt", Double(off))
                ChatPerfSignal.event("chat.seedMiss", String(item.id.prefix(2)))
                let states = measured[item.id]?.states.map { "r\($0.revision) f\($0.fold % 1000) \($0.height)" }.joined(separator: ", ") ?? ""
                ChatPerfSignal.event("chat.seedMissRow", "\(item.id)|\(heights[row])|\(preferred.size.height) item r\(item.revision) f\(item.fold % 1000) exact \(item.exact) est \(item.estimate) measured [\(states)]")
            }
        }
        measured[item.id, default: RowHeights()].record(Measured(revision: item.revision, fold: item.fold, width: width,
                                                                 height: preferred.size.height))
        return abs(preferred.size.height - heights[row]) > 0.25
    }

    override func invalidationContext(forPreferredLayoutAttributes preferred: UICollectionViewLayoutAttributes,
                                      withOriginalAttributes original: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(forPreferredLayoutAttributes: preferred, withOriginalAttributes: original)
        let row = preferred.indexPath.item
        guard row < items.count, let collectionView else { return context }
        let delta = preferred.size.height - heights[row]
        #if DEBUG
        // Rows above this one were resized since `tops` was last made.
        let staleTops = dirtyFrom.map { $0 < row } ?? false
        #endif
        heights[row] = preferred.size.height
        markDirty(row)
        if let cellResized, let shown = (preferred as? ChatRowAttributes)?.shown, shown.revision == items[row].revision,
           shown.fold == items[row].fold {
            cellResized(items[row].id, preferred.size.height)
        }
        // A row above what the reader sees grew or shrank: keep what they see in place.
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        // So does a row that starts above the top edge (the one coming in under the header as the
        // reader scrolls up): it grows or shrinks upward, out of sight, and every row below it on
        // screen stays where it is. Sized downward, it pushed the whole screen by its error.
        if !followsBottom(), let adjust = relayoutAdjust?(row, delta) {
            if adjust != 0 { context.contentOffsetAdjustment = CGPoint(x: 0, y: adjust) }
        } else if !followsBottom(), row < tops.count, tops[row] < visibleTop - 0.5 {
            context.contentOffsetAdjustment = CGPoint(x: 0, y: delta)
        }
        // A row resized after it was put in: what the steady list is built to keep at zero.
        ChatPerfSignal.count("chat.resizedRows")
        ChatPerfSignal.count("chat.resizedPt", Double(abs(delta)))
        if context.contentOffsetAdjustment.y == 0 { ChatPerfSignal.count("chat.resizedOnScreenPt", Double(abs(delta))) }
        #if DEBUG
        let shownState = (preferred as? ChatRowAttributes)?.shown
        ChatPerfSignal.event("chat.resized", "\(items[row].id.prefix(2)) \(items[row].exact ? "exact" : "est") \(shownState == nil ? "noState" : (shownState?.revision == items[row].revision ? "same" : "otherRev")) \(delta > 0 ? "+" : "-")")
        if ChatSteadyHeights.probes {
            let states = measured[items[row].id]?.states.map { "r\($0.revision) f\($0.fold % 1000) \($0.height)" }.joined(separator: ", ") ?? ""
            ChatPerfSignal.event("chat.seedMissRow", "\(items[row].id)|\(preferred.size.height - delta) RESIZED top \(Int(tops[row] - collectionView.contentOffset.y)) of \(Int(collectionView.bounds.height)) item r\(items[row].revision) f\(items[row].fold % 1000) exact \(items[row].exact) est \(items[row].estimate) shown r\(shownState?.revision ?? -1) f\((shownState?.fold ?? -1) % 1000) measured [\(states)]|\(preferred.size.height)")
        }
        #endif
        #if DEBUG
        ChatMotionLog.note(String(format: "agent selfsize row=%d delta=%.1f adjust=%.1f inh=%.3f", row, delta,
                                  context.contentOffsetAdjustment.y, UIView.inheritedAnimationDuration))
        ChatShiftRecorder.cause(String(format: "size %@%+.0f adj%.0f y%.0f%@", String(items[row].id.suffix(6)), Double(delta),
                                       Double(context.contentOffsetAdjustment.y), row < tops.count ? Double(tops[row] - visibleTop) : 0,
                                       staleTops ? " stale" : ""))
        #endif
        return context
    }
}

/// A row's layout attributes, and, from its cell's sizing pass, the state the cell drew when it
/// measured (`ChatTranscriptLayout.shouldInvalidateLayout(forPreferredLayoutAttributes:)`).
final class ChatRowAttributes: UICollectionViewLayoutAttributes {
    struct Shown: Equatable {
        /// The row the cell draws.
        var id: String
        var revision: Int
        var fold: Int
    }

    var shown: Shown?
    /// Laid out while a disclosure's spring runs (`ChatTranscriptLayout.holdsHeights`): the cell takes
    /// this size and does not size itself.
    var held = false

    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone)
        (copy as? ChatRowAttributes)?.shown = shown
        (copy as? ChatRowAttributes)?.held = held
        return copy
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? ChatRowAttributes, other.shown == shown, other.held == held else { return false }
        return super.isEqual(object)
    }
}

/// The transcript's collection view: reports each finished layout pass, where the
/// controller places the content against the composer (rows measured in that pass
/// changed the content height).
@MainActor
final class ChatTranscriptCollectionView: UICollectionView {
    var didLayout: (() -> Void)?
    /// The content is about to take a new height (before UIKit clamps the offset to it): a following
    /// transcript keeps its offset in range there (`ChatTranscriptController`).
    var willResizeContent: ((CGFloat) -> Void)?

    override var contentSize: CGSize {
        willSet {
            if abs(newValue.height - contentSize.height) > 0.01 { willResizeContent?(newValue.height) }
        }
    }

    /// Content insets are manual; the system top edge effect needs the same top
    /// boundary as the transcript content, even when the workspace host consumes
    /// the UIKit safe area.
    var edgeTopInset: CGFloat = 0 {
        didSet {
            if edgeTopInset != oldValue { safeAreaInsetsDidChange() }
        }
    }

    override var safeAreaInsets: UIEdgeInsets {
        var insets = super.safeAreaInsets
        insets.top = max(insets.top, edgeTopInset)
        return insets
    }

    /// The scroll indicator the app draws (`ListScrollKnob`, `ChatIndicatorMode.app`): placed after
    /// each layout pass as the system's is, flashed in its place, and a touch on it is its own
    /// (hit testing goes by the order the subviews were added in, and the cells come after it).
    var placeOwnIndicator: (() -> Void)?
    var flashOwnIndicator: (() -> Bool)?
    weak var ownIndicator: UIView?

    override func flashScrollIndicators() {
        if flashOwnIndicator?() == true { return }
        super.flashScrollIndicators()
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let ownIndicator, !ownIndicator.isHidden, ownIndicator.isUserInteractionEnabled, ownIndicator.frame.contains(point),
           self.point(inside: point, with: event) {
            return ownIndicator
        }
        return super.hitTest(point, with: event)
    }

    override func layoutSubviews() {
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("list.layoutSubviews", openMark) }
        super.layoutSubviews()
        didLayout?()
        placeOwnIndicator?()
        #if DEBUG
        laidOut?()
        openLaidOut?()
        #endif
    }

    #if DEBUG
    /// After each layout pass, the controller's placing included: the rows are where the offset has
    /// them (`ChatShiftRecorder` reads them here; nil unless it runs).
    var laidOut: (() -> Void)?
    /// The same moment, for the transcript controller's trace of a chat's open (`chat.openTrace`).
    var openLaidOut: (() -> Void)?

    // Every move of the offset that the reader's finger does not drive, with its callers, in the
    // motion log (`ChatMotionLog`, written by `-cmux-mobile-kbd-pin-trace`): what moved a chat
    // that was meant to stand still (I36).
    //
    // `dynamic`, as the bounds below: a Swift write to a plain override of a final class calls it
    // directly, past the Objective-C setter that key-value observing replaces, so an observer of
    // the offset heard none of the controller's writes (JumpReduceMotionTests' jump read no path
    // from #74389 on). Through `objc_msgSend` every write reaches observers, as before the override.
    override dynamic var contentOffset: CGPoint {
        willSet { settingOffset = true }
        didSet {
            settingOffset = false
            guard ChatMotionLog.isOn, !isTracking, abs(contentOffset.y - oldValue.y) > 0.01 else { return }
            let head = String(format: "agent write %.2f->%.2f dec=%d inh=%.3f by ", oldValue.y, contentOffset.y,
                              isDecelerating ? 1 : 0, UIView.inheritedAnimationDuration)
            ChatMotionLog.note(head + ChatMotionLog.callers())
        }
    }

    /// Inside a `contentOffset` write (which sets the bounds): a bounds move outside one (UIKit
    /// setting the bounds itself) is logged on its own.
    private var settingOffset = false

    override dynamic var bounds: CGRect {
        didSet {
            guard ChatMotionLog.isOn, !settingOffset, !isTracking, abs(bounds.minY - oldValue.minY) > 0.01 else { return }
            let head = String(format: "agent bounds %.2f->%.2f dec=%d inh=%.3f by ", oldValue.minY, bounds.minY,
                              isDecelerating ? 1 : 0, UIView.inheritedAnimationDuration)
            ChatMotionLog.note(head + ChatMotionLog.callers())
        }
    }

    #endif

    /// An animated scroll is starting and where it ends (`ChatTranscriptList.picturesToward`). Every
    /// build: the list sets it outside DEBUG (a Release build did not compile while this was DEBUG's).
    var animatedTarget: ((CGFloat) -> Void)?

    override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
        if animated { animatedTarget?(contentOffset.y) }
        #if DEBUG
        if animated, ChatMotionLog.isOn {
            let head = String(format: "agent animated-scroll %.2f->%.2f by ", self.contentOffset.y, contentOffset.y)
            ChatMotionLog.note(head + ChatMotionLog.callers())
        }
        #endif
        super.setContentOffset(contentOffset, animated: animated)
    }

    #if DEBUG
    override func scrollRectToVisible(_ rect: CGRect, animated: Bool) {
        if ChatMotionLog.isOn {
            let head = String(format: "agent scroll-rect y=%.1f h=%.1f animated=%d by ", rect.minY, rect.height, animated ? 1 : 0)
            ChatMotionLog.note(head + ChatMotionLog.callers())
        }
        super.scrollRectToVisible(rect, animated: animated)
    }

    // The scroll bench (`ChatScrollBench`) moves the offset as a finger or a fling does: while it
    // does, the transcript's own code reads the tracking and decelerating state it reads under one.
    var benchTracking = false
    var benchDecelerating = false
    override var isTracking: Bool { benchTracking || super.isTracking }
    override var isDragging: Bool { benchTracking || super.isDragging }
    override var isDecelerating: Bool { benchDecelerating || super.isDecelerating }

    /// The finger let go of the page past the rows held, in the room kept for turns not held, and
    /// the page glides on (`ChatTranscriptList.fingerLetGo`).
    var letGoInRoom = false

    /// The list ends a fling itself (`ChatTranscriptList.glideBack`): UIKit's, and the bench's stand-in for one.
    func endFling() {
        benchDecelerating = false
        endingFling = true
        haltScrollMomentum()
        endingFling = false
    }

    /// Inside `endFling`: UIKit stops its glide with a write of the offset it is at, which reports a scroll.
    private(set) var endingFling = false
    #endif
}

/// A transcript row's cell: SwiftUI content (`ChatRowView`) that measures its own height.
@MainActor
final class ChatRowCell: UICollectionViewCell {
    /// The row's revision and disclosures this cell draws (set when configured): what its
    /// measurements are of.
    var shown: ChatRowAttributes.Shown?

    /// A row is never inset by the window's top or bottom safe area. A cell under the status bar
    /// (or the transcript's header, which the collection view reports as its top safe area for the
    /// edge effect) passed that inset to its hosted view, which padded itself by it: the row was
    /// measured, and kept, up to 62 pt taller than it draws anywhere else. The side insets stay:
    /// in landscape they keep a row's text clear of the sensor housing.
    override var safeAreaInsets: UIEdgeInsets {
        let insets = super.safeAreaInsets
        return UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right)
    }

    /// The row's height measured before at a width for what it shows now (set when configured).
    /// It stands in for the first sizing pass after a configure only: a later pass comes from the
    /// content itself changing size, which is measured.
    var known: (height: CGFloat, width: CGFloat)?
    #if DEBUG
    var costKind = "?"
    /// The row's kind while the hosted-row census counts (`ChatHostedCensus`).
    var censusKind: String?
    #endif

    #if DEBUG
    /// Sizing passes this cell has measured in (`chat.fitMiss` says which was its first).
    private var fits = 0
    #endif

    override func preferredLayoutAttributesFitting(_ attributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        if (attributes as? ChatRowAttributes)?.held == true { return attributes }
        if let known {
            self.known = nil
            if abs(known.width - attributes.size.width) < 0.5, abs(known.height - attributes.size.height) < 0.5 { return attributes }
        }
        // A cell just made has not been laid out when it is first asked for its size: its content view
        // is 0 wide. A SwiftUI row that sizes itself against its container (a steered message's bubble
        // is 80% of it) wraps one letter wide there: 577 pt for a bubble of 43 pt, 2,326 pt for one of
        // 116 pt (the scroll bench, 2026-12-11: `chat.fitMiss` "st fit1 content 0 of 402"), 359 to
        // 1,885 pt on two iPhones (every one of their 13 first-show misses in five days). The row took
        // that height, and the cell's next fit, laid out by then, put it back. The off-screen measure
        // lays its cell out first (`ChatSteadyHeights.measure`), so the height the row went in at was
        // right both times. `chat.cellFit` at `cell` does the same here (the bench: 0 misses of 186).
        #if DEBUG
        let censusCpu = censusKind == nil ? 0 : ChatHostedCensus.cpuMs()
        defer { if let censusKind { ChatHostedCensus.cellWork(censusKind, cpuMs: ChatHostedCensus.cpuMs() - censusCpu) } }
        let contentWidth = contentView.bounds.width
        if abs(contentWidth - attributes.size.width) > 0.5 {
            ChatPerfSignal.count("chat.sizedUnlaid")
            if ChatListEngine.fitsCell {
                setNeedsLayout()
                layoutIfNeeded()
                if abs(contentView.bounds.width - attributes.size.width) > 0.5 {
                    contentView.frame = CGRect(x: 0, y: 0, width: attributes.size.width, height: attributes.size.height)
                }
            }
        }
        fits += 1
        #endif
        // The hosted view applies a new configuration, and a disclosure change its views read
        // themselves, in its own layout pass. Measured before it (the sizing pass right after a
        // reconfigure), it reported its old or a half-applied drawing, which was kept as the
        // row's height for the new state; its later update did not always size the cell again.
        contentView.setNeedsLayout()
        contentView.layoutIfNeeded()
        guard let fitted = attributes.copy() as? UICollectionViewLayoutAttributes else { return attributes }
        #if DEBUG
        let start = CACurrentMediaTime()
        defer { ChatRowCost.add(costKind, "measure", CACurrentMediaTime() - start) }
        #endif
        let size = contentView.systemLayoutSizeFitting(
            CGSize(width: attributes.size.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
        fitted.size = CGSize(width: attributes.size.width, height: max(1, ceil(size.height)))
        (fitted as? ChatRowAttributes)?.shown = shown
        #if DEBUG
        // Not laid out, and measured to another height than the row was laid out at: what the cell was.
        if abs(contentWidth - attributes.size.width) > 0.5, abs(fitted.size.height - attributes.size.height) > 0.5 {
            ChatPerfSignal.event("chat.fitMiss", String(format: "%@ fit%d content %.0f of %.0f win%d %.0f->%.0f", String((shown?.id ?? "?").prefix(2)), fits,
                                                        Double(contentWidth), Double(attributes.size.width), window == nil ? 0 : 1,
                                                        Double(attributes.size.height), Double(fitted.size.height)))
        }
        #endif
        return fitted
    }
}

#if DEBUG
/// `CMUX_MOBILE_CHAT_AXLOG=1`: the accessibility tree of the first native cell of each kind,
/// logged for the list rig (a check that does not need VoiceOver running).
@MainActor
enum ChatAccessibilityLog {
    static let isEnabled = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_AXLOG"] == "1"
    private static var logged: Set<String> = []

    static func log(kind: String, cell: ChatNativeRowCell) {
        guard isEnabled, logged.insert(kind).inserted else { return }
        Logger(subsystem: "dev.cmux.mobile", category: "frames").notice("FRAMELOG list-stress axtree \(kind, privacy: .public): \(cell.accessibilityDescription(), privacy: .public)")
    }
}

/// `CMUX_MOBILE_CHAT_ROWCOST=1`: main-thread time per transcript row kind (measure, layout,
/// configure), logged every 300 samples for the list rig.
@MainActor
enum ChatRowCost {
    static let isEnabled = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_ROWCOST"] == "1"
    private static var totals: [String: (count: Int, total: Double, max: Double)] = [:]
    private static var samples = 0
    /// The kind of the row being configured (its labels take it as theirs: `ChatTimedLabel`).
    static var current = "?"

    /// The calling thread's CPU time: what a loaded host cannot add to.
    static func cpuSeconds() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }

    /// Adds a plain number for `kind` (labels, pixels, characters), not a time.
    static func note(_ kind: String, _ what: String, _ value: Double) {
        guard isEnabled else { return }
        var entry = totals["\(kind).\(what)"] ?? (0, 0, 0)
        entry.count += 1
        entry.total += value
        entry.max = max(entry.max, value)
        totals["\(kind).\(what)"] = entry
    }

    /// The totals so far, and a fresh start (the scroll bench reports them per step).
    static func take() -> [String: [String: Double]] {
        defer { totals = [:] }
        return totals.mapValues { ["n": Double($0.count), "total": ($0.total * 100).rounded() / 100, "max": ($0.max * 100).rounded() / 100] }
    }

    static func add(_ kind: @autoclosure () -> String, _ phase: String, _ seconds: Double) {
        guard isEnabled else { return }
        let key = "\(kind()).\(phase)"
        var entry = totals[key] ?? (0, 0, 0)
        entry.count += 1
        entry.total += seconds * 1000
        entry.max = max(entry.max, seconds * 1000)
        totals[key] = entry
        samples += 1
        guard samples % 300 == 0 else { return }
        let line = totals.sorted { $0.value.total > $1.value.total }.prefix(24)
            .map { String(format: "%@ n=%d tot=%.0f avg=%.2f max=%.1f", $0.key, $0.value.count, $0.value.total, $0.value.total / Double($0.value.count), $0.value.max) }
            .joined(separator: " | ")
        Logger(subsystem: "dev.cmux.mobile", category: "frames").notice("FRAMELOG list-stress rowcost \(line, privacy: .public)")
    }
}
#endif

/// Drives the transcript's collection view from the store: rows built per changed turn
/// (`ChatTranscriptBuilder`), a diffable snapshot of stable row ids, and a reconfigure of
/// only the rows whose content changed (the streaming block, a finished tool call).
@MainActor
final class ChatTranscriptList: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching, AgentChatEarlierStager {
    let collectionView: ChatTranscriptCollectionView
    let layout: ChatTranscriptLayout
    private(set) var store: AgentChatStore
    let surface: AgentChatSurface
    /// What the list shows: the store's turns, or a subagent's transcript.
    private(set) var source: ChatTranscriptSource
    /// An agent chat's streaming answer at an even pace (`ChatStreamPace`); a subagent's transcript has none.
    private let pace: ChatStreamPace?
    var context: ChatRowContext { lookup.context }
    private(set) var builder: ChatTranscriptBuilder
    private let dataSource: UICollectionViewDiffableDataSource<Int, String>
    /// The rows by id and their environment, for the cells.
    private let lookup: ChatRowLookup
    private var rows: [String: ChatRow] {
        get { lookup.rows }
        set { lookup.rows = newValue }
    }
    private var revisions: ChatRowRevisions {
        get { lookup.revisions }
        set { lookup.revisions = newValue }
    }
    private var shownIDs: [String] = []
    /// Rows to reconfigure on the next reload although their content is the same (a code
    /// card shown in full).
    private var forced: Set<String> = []
    /// The first reload with a width lays out the newest rows on the spot (what opens on screen).
    private var primed = false
    /// Whether the transcript opens on its newest rows (primed on the main thread then). A
    /// transcript that opens at its top primes nothing: the rows on screen there lay themselves
    /// out as their cells come, and the rest off the main thread.
    var opensOnNewest: () -> Bool = { true }
    /// Builds nothing until the list has a width (a host that lays it out at once): a build
    /// without one weighs every row, and the first width weighs them all again.
    private let waitsForWidth: Bool
    /// Rows whose native layouts landed: weighed again on the next reload, the rest of their
    /// turn kept as shown.
    private var reweigh: Set<String> = []
    private var reweighTurns: Set<String> = []
    /// Each turn's rows as last shown: its build generation, row ids and layout items.
    private var shownTurns: [String: ShownTurn] = [:]

    private struct ShownTurn {
        var generation: Int
        var ids: [String]
        var items: [ChatTranscriptLayout.Item]
        /// The rows the items were weighed for.
        var rows: [ChatRow]
        /// Steady: rows whose exact height is not known yet (their items carry an estimate).
        var unready: Set<String> = []
    }

    /// The steady list core (`ChatListEngine`): rows' exact heights, known before they go in. Nil:
    /// the classic core.
    private let steady: ChatSteadyHeights?
    /// The list is as long as the whole chat (`ChatListLength`, the `chat.indicator` switch): nil,
    /// it is as long as the turns it holds.
    let length: ChatListLength?
    /// The whole chat's measure for whichever indicator shows the place in it: `length`'s own, or
    /// the one the app's indicator is placed from (`ChatIndicatorMode.app`, `placeGeometry`). Nil:
    /// the indicator shows the place in the turns held.
    let placeMeasure: ChatListLength?
    /// The scroll indicator the app draws (`ChatIndicatorMode.app`); nil in the other modes.
    let knob: ListScrollKnob?
    /// The turns before the rows in the list, in them and after them, as the last reload counted
    /// them (`keepRoom`).
    var placeTurns = (older: 0, held: 0, newer: 0)
    /// The place of the whole chat a finger on the app's indicator asked for, until the list is
    /// there (`seek(toPlace:)`).
    var wantedPlace: CGFloat?
    /// A seek that indicator started is on its way: the rows on screen stay until its page lands.
    var placeSeeks = false
    /// Pages are being read from the Mac toward `wantedPlace` with the list left as it is
    /// (`pursuePlace`), and the turns before that place.
    var placePursues = false
    var pursuedTurns = 0
    /// The list is at the place asked for (false: at the end of the rows held on the way there,
    /// and the pages read toward it move it on).
    var placeReached = false
    /// A finger took the app's indicator (the transcript controller stops following).
    var placeGrabbed: (() -> Void)?
    /// Steady: the turns in the list, always the newest ones (a turn above them goes in once every
    /// row of it has its exact height).
    private var committedTurns: Set<String> = []
    /// The spinners at the rows' top and bottom edges while a page is waited for (`placeEdgeSpinners`).
    let edgeSpinners = ChatEdgeSpinners()
    /// Called at the end of each reload, after the reader's rows are held where they were.
    var reloaded: (() -> Void)?
    /// `chat.openArrival` `rise`: a live change (not a replay) put rows under every row the list
    /// showed: a turn began. Called before the rows are applied.
    var turnBegan: (() -> Void)?
    /// An edge waits for a page: the spinners are placed again as the list scrolls.
    private var edgeWaits = false
    /// Steady: turns built but not in the list yet.
    private(set) var steadyWaitingTurns = 0
    #if DEBUG
    /// The block changed in this reload (the bench's `block` line): the room before, and the
    /// reader's first row with where it was on screen.
    private var edgeBlockChange: (before: CGFloat, after: CGFloat, row: String, y: CGFloat)?
    #endif
    /// Steady: turns after the last one in the list that wait for their heights (a page of newer
    /// turns read back from disk).
    private(set) var steadyWaitingBelow = 0
    /// Steady: turns that waited `steadyWaitSeconds` with nothing going in are put in as they are
    /// (rows without a height at their estimates, as the classic core does): a row that cannot be
    /// measured must not hold older history back.
    private var steadyWaitCheck: Task<Void, Never>?
    private var steadyForcesWaiting = false
    static let steadyWaitSeconds: Double = 2.5
    /// Steady: the visible row the layouts around the reader were last warmed at.
    private var steadyWarmedAt = Int.min / 2
    /// Steady: rows put in on the first reload whatever their heights cost (what opens on screen).
    static let steadyPrimeRows = 24
    /// Steady: rows a reload gives their exact height on the main thread at most, and for how long.
    /// (`CMUX_MOBILE_CHAT_SYNC_ROWS`, developer builds: a smaller bound for one launch, so the scroll
    /// bench reaches the rows past it on a chat whose turns are short.)
    static let steadySyncRows: Int = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_SYNC_ROWS"].flatMap({ Int($0) }) { return max(0, asked) }
        #endif
        return 96
    }()
    static let steadySyncSeconds: Double = 0.045
    /// `devswitch.chat.discloseRows` is `spring`: rows a tapped disclosure puts into the list or
    /// takes out of it (the steps under a "Worked for" line) go on the disclosure's spring, as a
    /// finished turn's fold does. `cut`: they are there, or gone, in one frame, and the rows under
    /// them with them.
    static var springsDisclosedRows: Bool {
        #if DEBUG
        if let bench = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_DISCLOSE_ROWS"] { return bench == "spring" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.discloseRows")) == "spring"
    }
    /// `resizeForFold`'s reload runs: rows it puts in or takes out go on the spring.
    private var disclosureSprings = false

    /// `devswitch.chat.lateRows` is `near`: of the rows past that bound, the ones on the reader's
    /// screen and one screen each way get their exact height in the same reload all the same
    /// (`steadyCommit`). `budget` (the default, today's behavior) leaves every row past the bound at
    /// its estimate until its height lands, on screen or not.
    static var measuresNear: Bool {
        #if DEBUG
        if let bench = benchLateRows { return bench == "near" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.lateRows")) == "near"
    }
    #if DEBUG
    private static let benchLateRows = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_LATE_ROWS"]
    /// Rows the last reload left in the list at estimated heights (the bench: one of them changing
    /// height on screen in a later reload is `chat.lateLanded`).
    private var benchLate: Set<String> = []
    #endif
    /// Steady: rows above the list measured ahead.
    static let steadyAhead = 600
    /// Steady: rows each side of the reader that keep their native layouts.
    static let steadyLayoutWindow = 400

    /// `devswitch.chat.landing = whole`, read when the list is made: a page of older turns is made
    /// ready before its turns go into the chat (`stageEarlier`) and goes in with one reload.
    private let landsWhole: Bool
    /// `chat.pageShift` at `once` (and `chat.landing` at `whole`, where a page goes in as one change,
    /// often taller than all that was loaded): a reader at rest is kept where they are through rows
    /// that go in above them (`ChatTranscriptLayout.givesShiftOnce`, `holdsReaderInUpdate`, and the
    /// controller's inset pass, which then reads the live content height).
    let keepsReaderThroughPage: Bool
    /// The list is inside its own update with the reader's row held (a page going in above them).
    /// The offsets UIKit writes inside the update are not the reader's: the controller takes up no
    /// following from them (`ChatTranscriptController.scrollViewDidScroll`).
    private(set) var holdsReaderInUpdate = false
    #if DEBUG
    /// `CMUX_MOBILE_CHAT_BENCH_SHIFT_TWICE=1`: `keepsReaderThroughPage` is off, so a bench run can show
    /// that it sees the page take a resting reader to the newest row (the `topwaitstream` pass with
    /// `CMUX_MOBILE_STRESS_PAGE_MS=3000`: one grab).
    static let benchShiftTwice = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_SHIFT_TWICE"] == "1"
    #endif
    /// The longest a page is held back while its rows are made ready. Past it the page goes in as it
    /// is, and the list takes what is not ready in over later reloads, as with the switch off.
    static let stageSeconds: Double = 1.5
    /// The longest of that spent waiting for the page's diffs (an edit's rows change when its diff is in).
    static let stageDiffSeconds: Double = 0.3
    /// Each frame's share of that work on the main thread: while the list rests, and while it moves.
    static let stageRestBudget: Double = 0.006
    static let stageScrollBudget: Double = 0.003
    /// SwiftUI rows measured in one frame while the list moves: once this much went to measuring,
    /// the next row waits for the next frame. A frame's measuring is then this plus one row at most
    /// (a row cannot be measured in parts; one costs 1 to 2 ms once its kind was measured before).
    static let stageMeasureBudget: Double = 0.002
    /// When the list's offset last changed: a finger, a fling, an animated scroll.
    private var lastScrollAt: CFTimeInterval = 0
    /// The rows move under the reader, so each frame's share of landing work is the smaller one.
    /// Not only a finger or a fling (`isTracking`, `isDecelerating`): a jump's animated scroll moves
    /// them too, and so does the scroll bench, which sets the offset itself each frame.
    private var isMoving: Bool {
        collectionView.isTracking || collectionView.isDecelerating || CACurrentMediaTime() - lastScrollAt < 0.1
    }
    /// The rows and turns of the page being made ready: not in the chat's turns yet, so a reload
    /// keeps what is held for them until they are (or until `stagedUntil`: the page never came).
    private var stagedRows: Set<String> = []
    private var stagedTurns: Set<String> = []
    private var stagedUntil: CFTimeInterval = 0
    /// Counts the pages made ready: a page whose work was overtaken (a new chat, a newer page) stops.
    private var stageEpoch = 0
    /// The native layouts on their way for the page being made ready.
    private var stageLayouts: [Task<Void, Never>] = []
    /// `whole`: waiting rows weighed again because their height had landed unnoticed, and at which revision.
    private var weighedAgain: [String: Int] = [:]
    /// `whole`, for turns that wait without having been made ready first (newer turns back from
    /// disk, a jump to the top, a page that ran out of time): the batches of native layouts still
    /// out for them, whether a reload is owed for heights that landed, and since when. The reload
    /// runs when the last batch and the last measured row are in, or after `wholeHoldSeconds`.
    private var wholeBatches = 0
    private var wholeOwed = false
    private var wholeSince: CFTimeInterval = 0
    static let wholeHoldSeconds: Double = 0.25
    /// SwiftUI rows' measured heights by what the row shows, kept after the row leaves the list (its
    /// page went to disk): the page back from disk takes them instead of a measure on the main
    /// thread. For one width and text size (`environmentChanged` drops them all).
    private var keptHosted: [String: KeptHeight] = [:]
    private struct KeptHeight {
        var mark: Int
        var fold: Int
        var width: CGFloat
        var height: CGFloat
    }

    #if DEBUG
    /// What asked for the reload about to run (the page landing ledger's reasons).
    private var reloadCause = "other"
    /// Turns that went in above the first one in the list during the reload running now.
    private var landEntered = 0
    /// The page landing going on: what it has cost the main thread so far. A landing is the stretch
    /// from a page's first work here (its rows made ready, or the reload its turns arrive in) to the
    /// reload after which no turn waits.
    private struct Landing {
        var began = CACurrentMediaTime()
        var opens = false
        var reloads = 0, applies = 0, measures = 0, madeNow = 0, kept = 0, slices = 0, turns = 0
        /// Reloads of this landing that looked at the last turn alone (`chat.reload` at `tail`).
        var tails = 0
        var cpuMs = 0.0, worstMs = 0.0
        var causes: [String: Int] = [:]
        /// Each reload in order: what asked for it, turns waiting before and after, turns that went in, list changes.
        var order: [String] = []
    }
    private var landing: Landing?
    #endif
    /// Rows that arrived live (after the replayed history): they fade in when first shown.
    private var fadeIn: Set<String> = []
    /// Older turns that came in above the rows shown and were weighed for holding (`reload`):
    /// each is held out at most once, until its native rows are laid out.
    private var heldOnce: Set<String> = []
    private(set) var loaded = false
    /// Applies (tests and the rig's log).
    private(set) var applies = 0
    /// The main actor's time in `reload`, in all (the scroll-up bench, `chat_scroll_fill_ui`: a
    /// page that lands between two frames costs the frame after it).
    private(set) var reloadTime: Duration = .zero
    /// Older history is read ahead as the reader scrolls (`readAheadIfNear`). Off, only the oldest
    /// row coming into view asks (`willDisplay`): the trigger before the read-ahead, which the
    /// scroll-up bench measures as its before.
    var readsAhead = true
    private(set) var lastReconfigured = 0
    /// Rows a reload weighed in full: compared, estimated, given a layout item (tests: a token
    /// weighs the rows it changed, not every row of its turn).
    private(set) var rowsWeighed = 0
    /// Rows offered to the warm-up (tests: once each, not every row on every reload).
    private(set) var warmUpOffers = 0
    /// Snapshot applies by `reload` (tests: a token whose rows keep their ids applies none).
    private(set) var snapshotApplies = 0
    /// Native layouts made on the main thread (tests: none for a streaming row off screen).
    var layoutsMadeNow: Int { lookup.layouts.madeNow }
    /// Native layouts made off the main thread.
    var layoutsMadeOffMain: Int { lookup.layouts.madeOffMain }

    /// `source`: what it shows (the store's turns when nil).
    init(store: AgentChatStore, surface: AgentChatSurface, source: ChatTranscriptSource? = nil, waitsForWidth: Bool = false) {
        self.waitsForWidth = waitsForWidth
        self.store = store
        self.surface = surface
        // An agent chat's own transcript; a subagent's keeps the classic core.
        steady = source == nil && ChatListEngine.isSteady ? ChatSteadyHeights() : nil
        // The whole-chat indicators are the steady list's (`ChatIndicatorMode`). `length` is read
        // with VoiceOver's state as the chat opens (the list's length is built for one of them);
        // the app's indicator gives way to the system's whenever VoiceOver is on (`refreshIndicator`).
        let indicator: ChatIndicatorMode = source == nil && ChatListEngine.isSteady ? .chosen : .pages
        let length = indicator == .length && !UIAccessibility.isVoiceOverRunning ? ChatListLength() : nil
        self.length = length
        placeMeasure = length ?? (indicator == .app ? ChatListLength() : nil)
        knob = indicator == .app ? ListScrollKnob() : nil
        pace = source == nil ? ChatStreamPace() : nil
        let source = source ?? .chat(store)
        self.source = source
        landsWhole = steady != nil && source.pagesHistory && ChatListEngine.landsWhole
        let shiftsOnce = landsWhole || (steady != nil && ChatListEngine.shiftsPageOnce)
        #if DEBUG
        keepsReaderThroughPage = shiftsOnce && !Self.benchShiftTwice
        #else
        keepsReaderThroughPage = shiftsOnce
        #endif
        let lookup = ChatRowLookup(context: ChatRowContext(store: store, surface: surface, turns: source.turns))
        self.lookup = lookup
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        builder.hidesLineWhileOlder = steady != nil && source.pagesHistory
        builder.turnRows = source.turnRows
        let layout = ChatTranscriptLayout()
        self.layout = layout
        lookup.layout = layout
        let collectionView = ChatTranscriptCollectionView(frame: .zero, collectionViewLayout: layout)
        self.collectionView = collectionView
        // Native rows (markdown blocks, the session line) are UIKit cells laid out off the main
        // thread. The rest keep SwiftUI, in one reuse pool per kind, so a reused cell's SwiftUI
        // tree is updated in place instead of built again.
        let hosted = ChatHostedRegistrations(lookup: lookup)
        dataSource = UICollectionViewDiffableDataSource(collectionView: collectionView) { [lookup] view, indexPath, id in
            if lookup.isNative(id) { return hosted.dequeueNative(view, indexPath, id) }
            return hosted.dequeue(view, indexPath, id)
        }
        super.init()
        lookup.showAll = { [weak self] id in self?.showAll(id) }
        // More of the streaming answer is shown: the same reload a store change makes (none while held).
        pace?.onReveal = { [weak self] in
            guard let self, !self.surface.holdsTranscript, !self.surface.pageOffScreen else { return }
            #if DEBUG
            self.reloadCause = "pace"
            #endif
            self.reload()
        }
        if pace != nil { surface.onPageShown = { [weak self] in self?.showAfterOffScreen() } }
        edgeSpinners.onDelay = { [weak self] in self?.placeEdgeSpinners() }
        if source.pagesHistory { watchEdgeWaits() }
        collectionView.prefetchDataSource = self
        layout.followsBottom = { [weak surface] in surface?.following ?? true }
        layout.measuresSettle = { [weak self] item in self?.measureSettles(item) ?? true }
        collectionView.backgroundColor = .clear
        collectionView.delegate = self
        collectionView.selfSizingInvalidation = .enabledIncludingConstraints
        collectionView.registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { [weak self] (_: ChatTranscriptCollectionView, _: UITraitCollection) in
            guard let self else { return }
            self.keepingReader {
                self.layout.forgetHeights()
                self.placeMeasure?.forget()
                self.environmentChanged()
            }
        }
        MemoryPressure.shared.register(self) { [weak self] in self?.relieveMemoryPressure() }
        if let pictures = lookup.pictures {
            // The pictures of text drawn ahead go at a memory warning, and at another look (light or
            // dark, contrast): the rows around the reader are asked for again in the new one.
            MemoryPressure.shared.register(pictures) { [weak pictures] in pictures?.relieve() }
            collectionView.registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self, UITraitUserInterfaceLevel.self,
                                                    UITraitDisplayScale.self]) { [weak self] (_: ChatTranscriptCollectionView, _: UITraitCollection) in
                self?.picturesAhead(again: true)
            }
            collectionView.animatedTarget = { [weak self] offset in self?.picturesToward(offset) }
        }
        // This list keeps the store's window while it shows it (`spillIfResting`); the store
        // keeps it on its own once the list goes (`AgentChatStore.boundsMemoryOffScreen`).
        if source.pagesHistory { store.shown(by: self) }
        layout.givesShiftOnce = keepsReaderThroughPage
        layout.relayoutAdjust = { [weak self] row, delta in
            guard let self, let place = self.relayoutReader, let heldAt = self.layout.row(of: place.id) else { return nil }
            // The reader left the place since (a jump, a seek, a glide): the usual rule.
            guard abs(self.collectionView.contentOffset.y - self.relayoutOffset) <= 2 else { return nil }
            // A row that fills the screen keeps the part of itself the reader is in at the top edge.
            let adjust = row < heldAt ? delta : row == heldAt ? delta * (place.depth ?? 0) : 0
            self.relayoutOffset = self.collectionView.contentOffset.y + adjust
            return adjust
        }
        if landsWhole {
            store.stager = self
            warmHostedSizing()
        }
        if let steady {
            layout.checksSeeds = !ChatListEngine.trustsMeasures
            steady.attach(to: collectionView)
            steady.context = { [weak lookup] in lookup?.context }
            steady.width = { [weak layout] in layout?.columnWidth ?? 0 }
            steady.isScrolling = { [weak collectionView] in collectionView.map { $0.isTracking || $0.isDecelerating } ?? false }
            steady.pending = { [weak self] id in self?.steadyPending(id) }
            steady.landed = { [weak self] ids in self?.layoutsReady(ids, hosted: true) }
            if landsWhole {
                steady.isScrolling = { [weak self] in self?.isMoving ?? false }
                steady.keepsSizers = true
                steady.measured = { [weak self] row, state, height in self?.keepHeight(row, fold: state.fold, height: height) }
                // A kept height its cell did not agree with: the cell's is kept.
                layout.cellResized = { [weak self] id, height in self?.keptHosted[id]?.height = height }
            }
            #if DEBUG
            steady.spent = { [weak self] cpuStart, rows in self?.landMeasured(cpuStart, rows) }
            #endif
        }
        attachIndicator()
        observe()
        reload()
    }

    /// The tab's session was replaced: show the new store's turns.
    func show(store: AgentChatStore) {
        guard store !== self.store else { return }
        topJump = nil
        firstPageAsked = false
        swapsThisOpen = nil
        seekLands = false
        placeSeeks = false
        wantedPlace = nil
        placeTurns = (0, 0, 0)
        layout.room = (0, 0)
        self.store.hidden(by: self)
        restsOffScreen = false
        if self.store.stager === self { self.store.stager = nil }
        store.shown(by: self)
        if landsWhole { store.stager = self }
        stageEpoch &+= 1
        stagedRows = []
        stagedTurns = []
        keptHosted = [:]
        wholeBatches = 0
        wholeOwed = false
        self.store = store
        source = .chat(store)
        lookup.context = ChatRowContext(store: store, surface: surface, turns: source.turns)
        builder = ChatTranscriptBuilder(diffs: store.diffs, mode: source.mode)
        builder.hidesLineWhileOlder = steady != nil && source.pagesHistory
        forgetRows()
        observe()
        reload()
    }

    /// The list shows nothing it showed: the next reload opens the chat (the newest screens are
    /// measured before they go in, the rest ahead of the reader).
    private func forgetRows() {
        rows = [:]
        revisions.removeAll()
        lookup.layouts.reset()
        lookup.shownNative = [:]
        lookup.shownPool = [:]
        primed = false
        shownIDs = []
        shownTurns = [:]
        tailBase = nil
        builtAtChange = nil
        observedAtChange = nil
        committedTurns = []
        steadyWaitingTurns = 0
        steadyWaitingBelow = 0
        steady?.reset()
        fadeIn = []
        heldOnce = []
        loaded = false
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        let shownID = dataSource.itemIdentifier(for: indexPath)
        // A cell made ahead (prefetched) before its row changed shows the row as it is now.
        if let id = shownID, lookup.stale.contains(id) { redraw(cell, id) }
        // The oldest turn shown came into view (the reader scrolled up, or the first page is
        // shorter than the screen): read the page before it. The list keeps the reader's rows
        // in place as it lands (`reload`'s anchor).
        if shownID == "session-start", source.pagesHistory, store.hasEarlierHistory, steadyWaitingTurns == 0 { store.loadEarlier() }
        // A subagent's oldest row in memory came into view: its newest page on disk comes back.
        if indexPath.item == 0, let earlier = source.earlier, earlier.canLoad() { earlier.load() }
        guard !fadeIn.isEmpty, let id = shownID, fadeIn.remove(id) != nil,
              !ChatStreamPace.reducesMotion else { return }
        cell.contentView.alpha = 0
        // motion: allow a 0.15 s fade of a newly arrived row; Reduce Motion skips it.
        UIView.animate(withDuration: 0.15, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) { cell.contentView.alpha = 1 }
    }

    /// The transcript controller's scroll handling (follow mode, the jump button, the keyboard).
    weak var scrollDelegate: (any UIScrollViewDelegate)?

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if landsWhole { lastScrollAt = CACurrentMediaTime() }
        holdFlingAtRows()
        scrollDelegate?.scrollViewDidScroll?(scrollView)
        knob?.scrolled(byFinger: scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating)
        readAheadIfNear()
        if edgeWaits { placeEdgeSpinners() }
        steadyWarmNear()
        measureStreamIfNear()
        if lookup.pictures != nil { picturesAhead() }
    }

    // MARK: Text drawn ahead (`chat.rowText` = picture)

    private var picturesAt = -CGFloat.greatestFiniteMagnitude
    private var picturesDown = true
    private var picturesSeen: (offset: CGFloat, time: CFTimeInterval) = (0, 0)
    private var picturesSpeed: CGFloat = 0
    /// The list's rows when the pictures were last asked for: how many, the first and the last.
    private var picturesRows: (count: Int, first: String?, last: String?) = (0, nil, nil)
    /// How far past the screen the pictures last asked for reach (the budget can cut the window short of what
    /// was wanted ahead), and the rows then asked for that had no layout to draw from yet.
    private var picturesReach = CGFloat.greatestFiniteMagnitude
    private var picturesMissing: [String] = []

    /// Where the list is about to be (an animated scroll's end, a jump's landing) and until when the
    /// rows there are asked for first, ahead of the ones on the way.
    private var picturesTarget: (offset: CGFloat, until: CFTimeInterval)?

    /// The list is going to `offset`: the text of the screen of rows there is drawn first.
    func picturesToward(_ offset: CGFloat) {
        guard lookup.pictures != nil else { return }
        picturesTarget = (offset, CACurrentMediaTime() + 1.5)
        picturesAhead(again: true)
    }

    /// Has the text of the native rows the reader is about to reach drawn off the main thread
    /// (`ChatRowPictures`): the screen, half a screen behind, and ahead as far as the list travels
    /// in a third of a second, from a screen and a half up to four screens.
    private func picturesAhead(again: Bool = false) {
        guard let pictures = lookup.pictures else { return }
        let offset = collectionView.contentOffset.y, screen = collectionView.bounds.height
        guard screen > 0 else { return }
        if reloading, !again {
            // The reload's own offset change (rows went in above the reader, who is kept on their rows): the
            // reader did not move. Read as motion, a page landing above a reader flinging up asked for the rows
            // below them, twice, and left the rows ahead waiting: where the pictures were asked for moves with it.
            let shift = offset - picturesSeen.offset
            picturesSeen.offset = offset
            picturesAt += shift
            if let target = picturesTarget { picturesTarget = (target.offset + shift, target.until) }
            return
        }
        let now = CACurrentMediaTime()
        let moved = offset - picturesSeen.offset
        let since = now - picturesSeen.time
        // Asked with no motion since the last look (a reload's end): the speed the list had a moment ago.
        var speed = picturesSpeed
        if abs(moved) >= 1 || since > 0.1 { speed = picturesSeen.time > 0 && since > 0 ? abs(moved) / CGFloat(since) : 0 }
        picturesSpeed = speed
        let down = abs(moved) < 1 ? picturesDown : moved > 0
        picturesSeen = (offset, now)
        let ahead = min(max(speed * 0.33, screen * 1.5), screen * 4)
        // Asked again once the reader moved half a screen (a third of what is drawn ahead, when that is more), or turned.
        // Sooner when the budget cut the last window short of that: half of what it reached past the screen.
        let step = min(max(screen / 2, ahead / 3), max(screen / 8, picturesReach / 2))
        guard again || down != picturesDown || abs(offset - picturesAt) >= step else { return }
        let askBegan = ChatTextCounts.cpuMs()
        defer {
            ChatTextCounts.add("chat.textAskMs", ChatTextCounts.cpuMs() - askBegan)
            ChatTextCounts.add("chat.textAsks")
        }
        picturesAt = offset
        picturesDown = down
        picturesRows = (layout.items.count, layout.items.first?.id, layout.items.last?.id)
        lookup.setPictureTraits(collectionView.traitCollection)
        // The screen, then what is ahead of the reader, then a screen and a half behind (those rows were drawn on
        // the way, and a reader who turns, or starts from rest the other way, is shown them before a new picture
        // could land), each nearest the reader first: a budget too small for all of it keeps them in that order.
        let behind = screen * 1.5
        var ids: [String] = []
        var listed = Set<String>()
        func list(_ more: [String]) {
            for id in more where listed.insert(id).inserted { ids.append(id) }
        }
        let onScreen = layout.ids(from: offset, to: offset + screen)
        list(down ? onScreen : onScreen.reversed())
        list(down ? layout.ids(from: offset + screen, to: offset + screen + ahead) : layout.ids(from: offset - ahead, to: offset).reversed())
        let aheadCount = ids.count
        list(down ? layout.ids(from: offset - behind, to: offset).reversed() : layout.ids(from: offset + screen, to: offset + screen + behind))
        var pinned = false
        if let target = picturesTarget {
            if now > target.until || abs(target.offset - offset) < screen / 2 {
                picturesTarget = nil
            } else {
                // The landing's rows first: the screen there and half a screen each side.
                let there = layout.ids(from: target.offset - screen / 2, to: target.offset + screen * 1.5)
                let landing = Set(there)
                ids = there + ids.filter { !landing.contains($0) }
                pinned = true
            }
        }
        // Where Jump to bottom and Jump to top land, after the rows around the reader: their cut shows a screen
        // at the list's end in one frame, with no time to draw it. Not an end whose turns are on disk or on the
        // Mac: the jump then shows another page's rows.
        var ends: [String] = []
        if !endsBeforeNewest, layout.room.after == 0 {
            ends += layout.ids(from: layout.contentHeight - screen * 2.5, to: layout.contentHeight).reversed()
        }
        if !(source.pagesHistory && store.hasEarlierHistory), layout.room.before == 0 {
            ends += layout.ids(from: topRest - screen / 2, to: topRest + screen * 2)
        }
        if !ends.isEmpty {
            let near = Set(ids)
            ids += ends.filter { !near.contains($0) }
        }
        // The running answer's last row changes before a picture of it could land: it is drawn as it shows.
        if store.isRunning, let last = shownIDs.last { ids.removeAll { $0 == last } }
        let asked = lookup.pictureWindow(ids)
        picturesReach = ahead
        if !pinned, asked.covered < min(aheadCount, ids.count), let top = layout.top(of: ids[asked.covered]) {
            picturesReach = max(0, down ? top - (offset + screen) : offset - top - (layout.height(of: ids[asked.covered]) ?? 0))
        }
        picturesMissing = asked.missing
        pictures.want(asked.jobs, window: asked.window)
        if !asked.missing.isEmpty { prepare(asked.missing, urgent: true) }
    }

    /// A row of the running answer that changed while the reader was far from it and has no height
    /// yet (`streamsOffScreen`), if any.
    private var streamUnmeasured: String?
    /// The turn last seen running (its rows far from a reader may still lack heights when it ends).
    private var lastRunningTurn: String?

    /// `devswitch.chat.reload` is `tail`: a reload after which only the chat's last turn can differ
    /// (a streamed reveal, a delta, a tool call starting in the running turn) builds and weighs that
    /// turn alone, and changes the list's rows, items and snapshot from its first row on. `whole`
    /// (the default, today's behavior) looks at every turn and makes the whole list's again: 0.7 ms
    /// a reload in a list of 200 rows and 2.1 ms in one of 2,900, 67 times a second while an answer
    /// streams (the stream bench, 2026-12-11). Anything else that changed (a turn before the last,
    /// the number of turns, a disclosure, a page, a seek, a width, a turn waiting for its heights)
    /// takes the whole path, as does every reload after one that ended early.
    static var reloadsTail: Bool {
        #if DEBUG
        if let bench = benchReload { return bench == "tail" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.reload")) == "tail"
    }
    #if DEBUG
    private static let benchReload = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_RELOAD"]
    /// The reload check (`CMUX_MOBILE_CHAT_RELOAD_CHECK`): 1, after every reload that took the tail
    /// path the whole path runs on the same state and must find nothing to change (`checkReload`);
    /// 2, after every reload (what the check counts with no tail path at all); N of 3 or more,
    /// after every Nth tail reload, so N - 1 tail reloads in a row go unchecked and what they
    /// leave together is checked.
    private static let checksReload = Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_RELOAD_CHECK"] ?? "") ?? 0
    private var tailsSinceCheck = 0
    #endif
    /// The list as the last reload left it, when the next one may be of the last turn alone: every
    /// turn in the list, and every row before the last turn's with its height. Taken by each reload
    /// and set again at its end, so a reload that ends early leaves the next one whole.
    private struct TailBase {
        var turnCount: Int
        var lastTurn: String
        /// Rows before the last turn's.
        var prefixRows: Int
        var columnWidth: CGFloat
        var shownTurnCount: Int
        var committedCount: Int
    }
    private var tailBase: TailBase?
    /// This reload is of the last turn alone.
    private struct TailPlan {
        var rows: ChatTurnRows
        var prefixRows: Int
        var turnCount: Int
    }
    /// The last reload took the tail path, and rows it left for a later reload to measure.
    private var tailed = false
    private var lateRows = 0
    #if DEBUG
    /// The last turn as the pace gave it to the last reload (the reload check's whole path builds from it).
    private var checkShown: AgentTurn?
    /// What the pace let go in that reload, and what it gave when the check asked it again.
    private var checkRelease: String?
    private var checkSecond: String?
    private var checkMismatches = 0
    /// `CMUX_MOBILE_CHAT_RELOAD_CHECK_PACE=again`: the check as it first was, asking the pace for the
    /// last turn a second time in one reload.
    static let checkAsksPaceAgain = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_RELOAD_CHECK_PACE"] == "again"
    /// `CMUX_MOBILE_CHAT_RELOAD_PLANT=N`: the launch's Nth tail reload builds one row of the wrong kind
    /// (the check must report it).
    static let plantAt = Int(ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_RELOAD_PLANT"] ?? "") ?? 0
    private var tailReloads = 0
    private var checkPlanted: String?
    /// `CMUX_MOBILE_CHAT_RELOAD_PLANT_KIND=context`: the planted difference is a wrong fact given to the
    /// last turn's build (whether the turn before it ended in its actions row), not a wrong row.
    static let plantsContext = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_RELOAD_PLANT_KIND"] == "context"
    /// The rows the last tail reload built for the last turn, and what the check's own build of that
    /// turn from nothing found apart from them.
    private var checkTailRows: [ChatRow]?
    private var checkRowsApart: String?
    private var checkForced = 0
    #endif
    /// Counts the store's changes the list was told of (`observe`): from any thread, as the
    /// observation calls back.
    private final class Changes: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func note() {
            lock.lock()
            count += 1
            lock.unlock()
        }
        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }
    private let storeChanges = Changes()
    /// `storeChanges` when `observe` last set the observation: while it is still that, nothing the
    /// list observes changed since (the observation tells of the first change only, and that one
    /// is counted before it lands).
    private var observedAtChange: Int?
    /// `storeChanges` at the last build of the turns made with nothing changed since the
    /// observation was set; nil when something had. While `storeChanges` is still that, no turn
    /// changed since that build: the observation set before it has not been told of a change.
    private var builtAtChange: Int?

    /// The reload of the last turn alone, or nil when the whole path must run (`reloadsTail`).
    private func tailPlan(_ base: TailBase, turns: [AgentTurn], shownLast: AgentTurn?, wrap: Bool) -> TailPlan? {
        guard steady != nil, loaded, primed, source.pagesHistory, forced.isEmpty,
              !store.hasNewerHistory, topJump == nil, !seekLands, !store.isSeeking,
              // The app's indicator is taking the list to a place; the page is off screen, rests there,
              // or is being brought up to date after it (the running answer shows in full then).
              wantedPlace == nil, !placePursues, !placeSeeks,
              !disclosureSprings, !Self.measuresNear,
              !surface.pageOffScreen, !showingAfterOffScreen, !restsOffScreen, !offScreenPending,
              // The answer ended with `chat.streamEnd` at ahead and the reader is away from it: the reload
              // leaves its far rows to be measured later (`endedTurn`), which the whole path does.
              !(Self.streamEndsAhead && !surface.following && lastRunningTurn != nil && (pace?.trailingTurn ?? source.runningTurn()) == nil),
              steadyWaitingTurns == 0, steadyWaitingBelow == 0, !steadyForcesWaiting,
              lookup.layouts.environment?.wrapCode == wrap, layout.columnWidth == base.columnWidth,
              turns.count == base.turnCount, let storeLast = turns.last, storeLast.id == base.lastTurn,
              reweighTurns.allSatisfy({ $0 == base.lastTurn }),
              shownTurns.count == base.shownTurnCount, committedTurns.count == base.committedCount,
              let shown = shownTurns[base.lastTurn], shownIDs.count == base.prefixRows + shown.ids.count,
              layout.items.count == shownIDs.count, source.frame() == nil else { return nil }
        let sameTurns = builtAtChange != nil && builtAtChange == storeChanges.value
        #if DEBUG
        // A diff landed since the last whole build (an edited-files card takes its counts): this reload is whole.
        if builder.diffMovedSinceTail { ChatPerfSignal.count("chat.tailDiffWhole") }
        #endif
        guard let rows = builder.buildTail(turns: turns, last: shownLast ?? storeLast, pendingPermission: store.pendingPermission,
                                           askOpen: store.pendingPermission != nil || store.pendingQuestion != nil,
                                           permissionBarHidden: surface.permissionBarHidden,
                                           earlierHistory: store.hasEarlierHistory, startLabels: store.startLabels,
                                           stamp: shownDisclosures, sameTurns: sameTurns,
                                           folds: { [disclosures = surface.disclosures] in disclosures.isOpen($0) }) else { return nil }
        // An id a row before the turn has, or two of its own alike (the whole path renames a repeat).
        var own = Set<String>(minimumCapacity: rows.rows.count)
        for row in rows.rows {
            guard own.insert(row.id).inserted else { return nil }
            if let at = layout.row(of: row.id), at < base.prefixRows { return nil }
        }
        return TailPlan(rows: rows, prefixRows: base.prefixRows, turnCount: base.turnCount)
    }

    #if DEBUG
    /// The reload check: the whole path, run on the state a reload just left, must change nothing.
    /// Counts `chat.reloadChecked`, and for each thing it changed `chat.reloadMismatch` and
    /// `chat.mismatch.<what>`. Not run when the reload left rows for a later one to measure.
    /// A turn the pace gave, for the reload check's log.
    private static func checkNote(_ turn: AgentTurn?) -> String {
        guard let turn else { return "the store's turn" }
        var end = "no answer"
        if case .message(let id, let text)? = turn.items.last { end = "\(id.suffix(12)) \(text.utf8.count) bytes" }
        return "a turn cut to \(turn.items.count) items ending \(end)"
    }

    private func checkReload() {
        guard lateRows == 0 else { return ChatPerfSignal.count("chat.reloadCheckSkipped") }
        let builds = builder.turnBuilds, weighed = rowsWeighed
        let ids = shownIDs, items = layout.items, heights = layout.heightsForCheck, height = layout.contentHeight, room = layout.room
        let committed = committedTurns, offset = collectionView.contentOffset.y
        let base = tailBase
        let rowsWere = rows
        builder.debugBuilt = []
        checkForced = 0
        checkRowsApart = nil
        reloadNow(tails: false, checking: true)
        let rebuilt = builder.debugBuilt ?? []
        builder.debugBuilt = nil
        var wrong: [String] = []
        // (The check's own build of the last turn is one more.)
        if builder.turnBuilds != builds + checkForced { wrong.append("builds") }
        if checkRowsApart != nil { wrong.append("rows") }
        if rowsWeighed != weighed { wrong.append("weighed") }
        if shownIDs != ids { wrong.append("ids") }
        if layout.items != items { wrong.append("items") }
        if layout.heightsForCheck != heights { wrong.append("heights") }
        if layout.contentHeight != height { wrong.append("contentHeight") }
        if layout.room.before != room.before || layout.room.after != room.after { wrong.append("room") }
        if committedTurns != committed { wrong.append("committed") }
        if dataSource.snapshot().itemIdentifiers != shownIDs { wrong.append("snapshot") }
        if lastReconfigured != 0 { wrong.append("changed") }
        if collectionView.contentOffset.y != offset { wrong.append("offset") }
        ChatPerfSignal.count("chat.reloadChecked")
        if !wrong.isEmpty {
            ChatPerfSignal.count("chat.reloadMismatch")
            checkMismatches += 1
            // For the bench's log: the first row the two paths weighed apart, the turns the whole path
            // built again, and what the pace did in this reload.
            let tag = "#\(checkMismatches) "
            let now = layout.items
            let lastTurn: String? = store.turns.last?.id
            var rowNote = "no row apart"
            let apart: Int? = items.indices.first { $0 < now.count && items[$0] != now[$0] }
            if let apart {
                let was = items[apart], new = now[apart]
                let wasRow: ChatRow? = rowsWere[was.id]
                let newRow: ChatRow? = rows[new.id]
                let place: String = newRow?.turnID == lastTurn ? "the last turn" : "an earlier turn"
                let wasKind: String = wasRow?.costKind ?? "?"
                let newKind: String = newRow?.costKind ?? "?"
                let wasSize: Int = wasRow.map { String(describing: $0.kind).count } ?? -1
                let newSize: Int = newRow.map { String(describing: $0.kind).count } ?? -1
                let sameRevision: String = was.revision == new.revision ? "same" : "new"
                rowNote = "row \(apart) of \(items.count) in \(place) kind \(wasKind)->\(newKind) size \(wasSize)->\(newSize)"
                rowNote += " revision \(sameRevision) height \(Int(was.estimate))->\(Int(new.estimate)) id \(was.id)"
            }
            ChatPerfSignal.event("chat.mismatchDetail", tag + wrong.joined(separator: " ") + " | " + rowNote)
            let builtNote: String = rebuilt.map { $0 == lastTurn ? "last" : String($0.suffix(8)) }.joined(separator: ",")
            var state = "whole path built \(rebuilt.count) turns [\(builtNote)] first \(base?.prefixRows ?? -1) running \(store.isRunning) following \(surface.following)"
            if let checkPlanted { state += " planted \(checkPlanted)" }
            ChatPerfSignal.event("chat.mismatchDetail", tag + state)
            if let checkRowsApart { ChatPerfSignal.event("chat.mismatchDetail", tag + "built again from nothing: " + checkRowsApart) }
            ChatPerfSignal.event("chat.mismatchDetail", tag + "pace, the reload's ask: " + (checkRelease ?? "let nothing go"))
            let again: String = Self.checkAsksPaceAgain ? "second ask gave the same turn" : "not asked again"
            ChatPerfSignal.event("chat.mismatchDetail", tag + "pace, the check: " + (checkSecond ?? again))
        }
        checkPlanted = nil
        // Nothing changed: the next reload may still be of the last turn alone.
        if wrong.isEmpty { tailBase = base }
        for what in wrong { ChatPerfSignal.count("chat.mismatch.\(what)") }
    }
    #endif
    /// A bench's reload counts are also taken in main-thread CPU time (`chat.reloadCpuMs` and its
    /// parts): on a busy host the wall time of a reload measures the host. Off with no bench.
    static let countsCPU = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH"] == "1"
    static func cpuMs() -> Double { countsCPU ? Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 : 0 }
    /// `devswitch.chat.streamEnd` is `ahead`: when a turn ends with a reader far above it, the rows
    /// the stream left unmeasured are laid out off the main thread and take their heights as they
    /// land, where `now` (the default, today's behavior) lays them all out in the reload that ends
    /// the turn (46 rows of a 4,000-word answer: 27 ms of one frame, the stream bench 2026-12-11).
    static var streamEndsAhead: Bool {
        #if DEBUG
        if let bench = benchStreamEnd { return bench == "ahead" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.streamEnd")) == "ahead"
    }
    #if DEBUG
    private static let benchStreamEnd = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_STREAM_END"]
    #endif

    /// `devswitch.chat.hostedWarm` at `rest`: the SwiftUI rows a turn shows as it starts (the
    /// working line, a tool call's line, a group of calls) are built once in the off-screen sizer
    /// about a second after the chat's rows load, one a frame, while nothing moves. Today (`use`)
    /// the first of each a launch shows is built as its turn starts: the types' first use held the
    /// main thread 17 to 23 ms in the frame the working line came in, and 8 to 10 ms at the first
    /// call (the stream bench, 2026-12-11). Developer builds only, read once a launch;
    /// `CMUX_MOBILE_CHAT_HOSTED_WARM` says it for one launch.
    static let warmsHosted: Bool = {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_HOSTED_WARM"] { return asked == "rest" }
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.hostedWarm")) == "rest"
        #else
        return false
        #endif
    }()
    private var hostedWarmed = false

    /// Starts the warm-up once (`warmsHosted`): a row of each kind, measured as any hosted row is.
    private func warmHostedOnce() {
        guard Self.warmsHosted, !hostedWarmed, steady != nil, var working = lookup.rows.values.first else { return }
        hostedWarmed = true
        working.id = "warm-working"
        working.kind = .working(label: "Working", since: nil)
        // A call's line and a group of calls as they show while they run: SwiftUI views then (native rows at rest),
        // and a finished turn's calls are folded away, so none is among the rows to copy.
        var tool = working
        tool.id = "warm-tool"
        tool.kind = .tool(ACPToolCall(id: "warm-tool", title: "Read file", kind: .read))
        var group = working
        group.id = "warm-group"
        group.kind = .toolGroup([ACPToolCall(id: "warm-a", title: "Read file", kind: .read, status: .completed),
                                 ACPToolCall(id: "warm-b", title: "Search", kind: .search)], turnRunning: true)
        let warm = [working, tool, group]
        Task { @MainActor [weak self] in
            var rows = warm
            var tries = 0
            while !rows.isEmpty, tries < 60 {
                tries += 1
                // A cadence for work nobody waits on, not a wait on any state.
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, let steady = self.steady else { return }
                let view = self.collectionView
                let width = self.layout.columnWidth
                // Not under a finger, a fling, a reload or a running turn: a frame nobody is watching move.
                guard width > 0, view.window != nil, !view.isDragging, !view.isDecelerating, !self.reloading, !self.store.isRunning else { continue }
                _ = steady.measure(rows.removeFirst(), context: self.lookup.context, width: width, fromText: false)
                ChatPerfSignal.count("chat.hostedWarm")
            }
        }
    }

    /// `devswitch.chat.streamTail` `ahead`: the running answer's last block, once long, is laid out
    /// off the main thread. Its row keeps the text it was last laid out with until the next layout
    /// lands (one reveal behind the stream), so a reveal costs the main thread the same whatever
    /// the block's length. Today (`now`) every reveal builds and measures the whole block here.
    static var tailsAhead: Bool {
        #if DEBUG
        if let bench = benchStreamTail { return bench == "ahead" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.streamTail")) == "ahead"
    }
    #if DEBUG
    private static let benchStreamTail = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_STREAM_TAIL"]
    #endif
    /// Blocks from this many bytes on are laid out ahead: a shorter one costs less than it saves.
    static let tailAheadBytes = 1024
    /// A landed layout no reveal took shows by itself after this long (the stream stands still).
    static let tailShowsWithinNanoseconds: UInt64 = 50_000_000
    private struct TailAhead {
        var id: String
        var row: ChatRow
        var expanded: Bool
        var token: Int
        var landed = false
        var layout: ChatNativeLayout?
        var environment: ChatNativeEnvironment?
        /// Its text drawn with the layout (`chat.tailPicture`), and the look they were drawn for.
        var pictures: [ChatTextPicture?]?
        var look: Int?
    }
    /// The key of the pictures last kept for the tail (`chat.tailPicture`).
    private var tailPictures: ChatRowPictures.Key?
    /// The tail layout on its way or landed, one at a time.
    private var tailAhead: TailAhead?
    private var tailToken = 0

    private static func tailIsLong(_ row: ChatRow) -> Bool {
        guard case .block(_, let block) = row.kind else { return false }
        switch block.kind {
        case .paragraph(let text), .quote(let text): return text.utf8.count >= tailAheadBytes
        case .code(_, let code, _): return code.utf8.count >= tailAheadBytes
        default: return false
        }
    }

    /// Starts the streaming tail's layout off the main thread (`tailAhead`). False: nothing could
    /// be started (no width yet) and the row is laid out here as ever.
    private func layTailAhead(_ row: ChatRow, expanded: Bool) -> Bool {
        tailToken &+= 1
        let token = tailToken
        let deadline = Self.tailShowsWithinNanoseconds
        let draw: ChatRowPictures.Look? = {
            guard ChatRowPictures.drawsTailAhead, lookup.pictures != nil, let traits = lookup.pictureTraits,
                  let look = lookup.pictureKey(row.id)?.look else { return nil }
            return ChatRowPictures.Look(look: look, scale: max(traits.displayScale, 1), traits: traits)
        }()
        let started = lookup.layouts.makeAside(row.kind, id: row.id, expanded: expanded, draw: draw) { [weak self] layout, environment, pictures in
            guard let self, var ahead = self.tailAhead, ahead.token == token else { return }
            ahead.layout = layout
            ahead.environment = environment
            ahead.pictures = pictures
            ahead.look = draw?.look
            ahead.landed = true
            self.tailAhead = ahead
            // The next reveal's reload shows it. When the stream stands still (a tool call starts,
            // the answer's last words) none comes, so one is made after a deadline, not a wait
            // on anything.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: deadline)
                guard let self, let ahead = self.tailAhead, ahead.token == token, ahead.landed else { return }
                self.reweighTurns.insert(ahead.row.turnID)
                self.reload()
            }
        }
        tailAhead = started ? TailAhead(id: row.id, row: row, expanded: expanded, token: token) : nil
        return started
    }
    private(set) var reloading = false

    /// The reader nears the running answer's unmeasured rows: they get their heights now, before
    /// their cells show. Nothing else would give them one while the answer stands still (a tool call
    /// running, no tokens): a fling or a jump to the bottom then showed the call's line at its 32 pt
    /// guess and grew it to 66 under the reader.
    private func measureStreamIfNear() {
        guard let id = streamUnmeasured, let top = layout.top(of: id) else { return }
        let view = collectionView.bounds
        guard top < view.maxY + 4 * view.height, top + (layout.height(of: id) ?? 0) > view.minY - 4 * view.height else { return }
        streamUnmeasured = nil
        if reloading {
            Task { @MainActor [weak self] in self?.reload() }
        } else {
            reload()
        }
    }

    /// Older history is read well before the top shows: within `AgentChatStore.readAheadScreens`
    /// screens of the oldest row, on every scroll step and after every reload (a page that
    /// landed and still leaves the reader near the top asks for the next). The source holds one
    /// more page ahead, so a fling up meets rows, never an empty top. Not on the tab grid's
    /// card, which holds its transcript.
    /// A jump to the top is going through the pages before the first row (the transcript
    /// controller's `topIntent`), or the controller is putting the reader back at the top after a
    /// reload: not the reader's scroll, so it asks for no page here. The controller asks for the
    /// page before once a frame (`readOlderForTop`); asked for here as well, at each offset it
    /// set, two pages (or more) went in within one frame.
    var placingAtTop = false

    private func readAheadIfNear() {
        if placingAtTop { return }
        // Far over the room kept for turns on disk: the page there, not the pages on the way.
        if seekIfOverRoom() { return }
        // A subagent's window reads its pages off disk the same way (`SubagentWindow`).
        if readsAhead, loaded, !surface.holdsTranscript, let earlier = source.earlier, earlier.canLoad() {
            let screensAbove = screensToRows(.up)
            if screensAbove.isFinite, screensAbove < AgentChatStore.readAheadScreens { earlier.load() }
            return
        }
        // Newer turns on disk come back the same way, toward the reader scrolling down.
        if steady != nil, readsAhead, source.pagesHistory, loaded, !surface.holdsTranscript, store.hasNewerHistory,
           !store.isLoadingNewer, steadyWaitingBelow == 0 {
            let screensBelow = screensToRows(.down)
            if screensBelow.isFinite, screensBelow < AgentChatStore.readAheadScreens {
                if landsWhole, store.stager !== self { store.stager = self }
                store.loadNewer()
            }
        }
        guard readsAhead, source.pagesHistory, loaded, !surface.holdsTranscript, store.hasEarlierHistory, !store.isLoadingEarlier else { return }
        // Steady: the page that landed goes in first; the next is asked for from where the reader is then.
        guard steadyWaitingTurns == 0 else { return }
        // The shared paged-list measure (`PagedList`'s `.up` edge): screens of history above the reader.
        let screensAbove = screensToRows(.up)
        guard screensAbove.isFinite else { return }
        // The list whose reader nears the top is the one that makes the page ready (the chat may
        // have another list: its card on the tab grid).
        if landsWhole, store.stager !== self { store.stager = self }
        store.readAhead(screensAbove: screensAbove)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // A finger scrolls the list itself: a place the indicator asked for is dropped.
        if !placeSeeks { wantedPlace = nil }
        // So is the place a relayout holds: the reader moves from it.
        endRelayoutHold("drag")
        scrollDelegate?.scrollViewWillBeginDragging?(scrollView)
    }

    /// A tap on the status bar: the transcript controller goes to the top its own way (`scrollTranscript`).
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        scrollDelegate?.scrollViewShouldScrollToTop?(scrollView) ?? true
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        #if DEBUG
        fingerLetGo(willDecelerate: decelerate)
        #endif
        scrollDelegate?.scrollViewDidEndDragging?(scrollView, willDecelerate: decelerate)
        if !decelerate {
            knob?.rested()
            spillIfResting()
            spillAroundReader()
            steadyTrimLayouts(window: Self.steadyLayoutWindow)
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scrollDelegate?.scrollViewDidEndDecelerating?(scrollView)
        knob?.rested()
        spillIfResting()
        spillAroundReader()
        steadyTrimLayouts(window: Self.steadyLayoutWindow)
    }

    // MARK: Memory

    /// The reader rests at the newest turn: turns past the window go to disk
    /// (`AgentChatStore.spillOlder`), and scrolling up brings them back. Not on the tab grid's
    /// card, which holds its transcript.
    func spillIfResting() {
        guard source.pagesHistory, surface.following, !surface.holdsTranscript, !collectionView.isTracking,
              store.turns.count > AgentChatStore.windowTrigger else { return }
        store.spillOlder(keeping: AgentChatStore.windowKeep)
    }

    /// Whether newer turns wait on disk below the last row (the list's end is not the chat's).
    var endsBeforeNewest: Bool { source.pagesHistory && store.hasNewerHistory }

    /// The reader goes to the newest turn (Jump to bottom): with newer turns on disk, the list
    /// becomes the newest turns at once, and what the reader left is older history.
    func showNewest() {
        topJump = nil
        guard endsBeforeNewest else { return }
        // (A page being made ready goes in first, as it is: `stopStaging`.)
        store.collapseToNewest()
        reload()
    }

    /// Called once the chat's first page is in the list (`showOldest`).
    private var topJump: (() -> Void)?
    /// A seek's page is on its way (`seekIfOverRoom`): the list opens on its first turns when it lands.
    var seekLands = false
    /// Stands in a turn's `unready` rows for its edited-files card while that is worked out.
    static let diffWait = "~diff"
    private var landWaitBegan: CFTimeInterval?
    private var landWaitCheck: Task<Void, Never>?

    /// Whether the page about to open the list still waits for a card of its first turns, for
    /// at most a third of a second.
    private func landHolds(_ turns: [AgentTurn]) -> Bool {
        let now = CACurrentMediaTime()
        let began = landWaitBegan ?? now
        landWaitBegan = began
        guard now - began < 0.35, turns.prefix(8).contains(where: { turn in
            guard turn.status != .running, case .none = store.diffs.changeSet(for: turn) else { return false }
            return true
        }) else { return false }
        if landWaitCheck == nil {
            landWaitCheck = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                guard let self else { return }
                self.landWaitCheck = nil
                self.reload()
            }
        }
        return true
    }
    #if DEBUG
    private static let benchNamesRows = ChatScrollBench.isRequested
    /// The bench's control (`CMUX_MOBILE_CHAT_SPILL_CONTROL=1`): the window is kept as it was before
    /// each side spilled on its own and Jump to top went by one seek, to measure what those changed.
    static let spillWaitsForAll = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_SPILL_CONTROL"] == "1"
    #else
    static let spillWaitsForAll = false
    #endif
    /// The reader goes to the chat's first turn (Jump to top) while it is on this phone's disk:
    /// the list becomes the chat's first page at once, laid out before it shows, and `landed` is
    /// called when it is in. False: the first turn is in memory (or still on the Mac), and the
    /// list scrolls there.
    func showOldest(_ landed: @escaping () -> Void) -> Bool {
        guard steady != nil, source.pagesHistory, loaded else { return false }
        if store.collapseToOldest() || store.showFirstPage() {
            topJump = landed
            return true
        }
        // The Mac has turns before the oldest on this phone's disk: the window goes to the oldest
        // there in one seek (the rows on screen stay until its page is in), not through every
        // page on the way, and the jump goes on to the Mac's from there (`readOlderForTop`).
        // A chosen jump route (`devswitch.chat.jumpTop` not `pages`) waits for the chat's first
        // page instead (`showFirstPage`, `waitForFirstPage`), so it takes no seek here.
        guard !ChatJumpTop.swaps, !Self.spillWaitsForAll, !surface.holdsTranscript, !seekLands, steadyWaitingTurns == 0, steadyWaitingBelow == 0,
              store.turnsOnDisk > 2 * Self.seekPageTurns, store.seek(toHeld: 0) else { return false }
        seekLands = true
        placeSeeks = true
        wantedPlace = nil
        topJump = landed
        ChatPerfSignal.count("chat.seeks")
        return true
    }

    /// Whether turns before the first one in the list are elsewhere (on disk, on the Mac) and a
    /// jump to the top can show the chat's first page in their place (`showOldest`), now or once
    /// it is read. False: the first turn is in the list, or this list pages another way.
    var pagesToTop: Bool {
        steady != nil && source.pagesHistory && loaded && store.hasEarlierHistory
            && (store.source.readsFirstPage || !store.earlierOnMac)
    }

    /// The chat's first page is read ahead once the chat has been open for a moment
    /// (`AgentChatStore.readFirstPageAhead`), so a jump to the top has it.
    private var firstPageAsked = false
    static let firstPageDelay: Duration = .milliseconds(1500)

    /// Whether the jump to top reads the first page ahead, asked once per open: this runs at every
    /// layout the list lands, and the answer reads the process environment and the defaults.
    private var swapsThisOpen: Bool?

    private func readFirstPageAheadOnce() {
        guard !firstPageAsked, steady != nil, source.pagesHistory, loaded, store.earlierOnMac else { return }
        let swaps = swapsThisOpen ?? ChatJumpTop.swaps
        swapsThisOpen = swaps
        guard swaps else { return }
        #if DEBUG
        // The bench's jump before the first page is read: `CMUX_MOBILE_CHAT_BENCH_NO_FIRST_PAGE_AHEAD=1`.
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_NO_FIRST_PAGE_AHEAD"] == "1" { return }
        #endif
        firstPageAsked = true
        Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(for: Self.firstPageDelay)
            self?.store.readFirstPageAhead()
        }
    }

    // MARK: Edge spinners

    /// A page starts or stops being read (`AgentChatStore.isLoadingEarlier`, `isLoadingNewer`,
    /// `isSeeking`): the spinners are placed again. Its own observation, so a page asked for
    /// costs the list no reload.
    private func watchEdgeWaits() {
        withObservationTracking {
            // Read whatever `placeEdgeSpinners` returns early on, so the next change is seen.
            _ = store.isLoadingEarlier
            _ = store.isLoadingNewer
            _ = store.isSeeking
            placeEdgeSpinners()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.watchEdgeWaits() }
        }
    }

    /// The block of room kept at each edge turns can still come from (`ChatEdgeSpinners.block`):
    /// before the first row while older turns are on the Mac, on disk or waiting for their heights,
    /// after the last while newer ones are on disk or waiting. It is room, not a row, and it is set
    /// only here, inside a reload, which holds the reader's rows.
    ///
    /// The top block goes when the chat's first turn is in the list. A reader who is looking at
    /// the block then, with fewer rows gone in above them than the block is tall, has no offset to
    /// be held by: what is missing stays as room until a later reload can take it.
    func keepEdgeBlocks(older waitingAbove: Bool, newer waitingBelow: Bool, anchors: [(id: String, top: CGFloat)], offset: CGFloat) {
        guard steady != nil, source.pagesHistory else { return }
        #if DEBUG
        let was = layout.room
        defer {
            if loaded, layout.room != was, let held = anchors.first {
                edgeBlockChange = (was.before, was.after, held.id, held.top - offset)
            } else if !loaded {
                // The list's first reload (a chat screen opened): what it opens with.
                ChatPerfSignal.event("chat.edgeBlock", String(format: "open before %.0f after %.0f onDisk %d newerOnDisk %d turns %d",
                                                              layout.room.before, layout.room.after, store.turnsOnDisk, store.newerOnDisk, store.turns.count))
            }
        }
        #endif
        let older = store.hasEarlierHistory || waitingAbove
        let newer = store.hasNewerHistory || waitingBelow
        let first = layout.items.first?.gap ?? 0
        let before = older ? ChatEdgeSpinners.block - first : 0
        let after = newer ? max(0, ChatEdgeSpinners.blockBottom - layout.trailingGap) : 0
        if length != nil {
            // As long as the whole chat: the room for the turns not held is the block, and more.
            layout.room = (max(layout.room.before, before), max(layout.room.after, after))
            return
        }
        var room = (before: max(0, before), after: after)
        if !older, layout.room.before > 0 {
            layout.room.before = 0
            if let held = anchors.first(where: { layout.top(of: $0.id) != nil }), let top = layout.top(of: held.id) {
                let lowest = -collectionView.adjustedContentInset.top
                room.before = min(ChatEdgeSpinners.block, max(0, lowest - (offset + top - held.top)).rounded(.up))
            }
        }
        layout.room = room
    }

    #if DEBUG
    /// The reader's row after the reload that changed the block: where it is on screen now.
    func noteEdgeBlockChange() {
        guard let change = edgeBlockChange else { return }
        edgeBlockChange = nil
        let y = layout.top(of: change.row).map { $0 - collectionView.contentOffset.y }
        ChatPerfSignal.event("chat.edgeBlock", String(format: "before %.0f>%.0f after %.0f>%.0f row %@ y %.1f>%@ first %@ atTop %d",
                                                      change.before, layout.room.before, change.after, layout.room.after, change.row, change.y,
                                                      y.map { String(format: "%.1f", $0) } ?? "gone", shownIDs.first ?? "-",
                                                      collectionView.contentOffset.y <= topRest - collectionView.adjustedContentInset.top + 0.5 ? 1 : 0))
    }
    #endif

    /// Where the list rests at its top: the rows' top, with the paging block in sight above them
    /// while it is kept.
    var topRest: CGFloat {
        let before = layout.room.before
        guard steady != nil, source.pagesHistory, store.hasEarlierHistory || steadyWaitingTurns > 0 else { return before }
        return max(0, before - ChatEdgeSpinners.block + (layout.items.first?.gap ?? 0))
    }

    /// The spinner at the edge a page is waited for (`ChatEdgeSpinners`): at once for a page the
    /// Mac reads, after `ChatEdgeSpinners.diskDelay` for one off this phone's disk or one whose
    /// rows are being measured. Each sits in its edge's block (`keepEdgeBlocks`), and, where the
    /// list is as long as the whole chat (`ChatListLength`) and the reader is over the room kept
    /// for turns not held, in the middle of what they see.
    func placeEdgeSpinners() {
        let list = collectionView
        guard source.pagesHistory, loaded, !surface.holdsTranscript, !shownIDs.isEmpty else {
            edgeSpinners.set(.top, wait: .none, center: nil, in: list)
            edgeSpinners.set(.bottom, wait: .none, center: nil, in: list)
            edgeWaits = false
            return
        }
        let bounds = list.bounds
        let inset = list.adjustedContentInset
        let seen = CGRect(x: bounds.minX, y: bounds.minY + inset.top, width: bounds.width,
                          height: max(0, bounds.height - inset.top - inset.bottom))
        let before = layout.room.before
        let rowsEnd = before + layout.rowsHeight
        let overBefore = length != nil && seen.maxY <= before
        let overAfter = length != nil && seen.minY >= rowsEnd && layout.room.after > 0

        var top = ChatEdgeSpinners.Wait.none
        if store.isLoadingEarlierFromMac {
            top = .mac
        } else if store.isLoadingEarlier || steadyWaitingTurns > 0 || (store.isSeeking && overBefore) {
            top = .phone
        }
        var bottom = ChatEdgeSpinners.Wait.none
        if store.isLoadingNewerFromMac {
            bottom = .mac
        } else if (store.isLoadingNewer && !(store.isSeeking && overBefore)) || steadyWaitingBelow > 0 {
            bottom = .phone
        }

        let side = ChatEdgeSpinners.side, inner = ChatEdgeSpinners.inner
        var topCenter: CGPoint?
        if top != .none {
            if overBefore {
                topCenter = CGPoint(x: seen.midX, y: seen.midY)
            } else if let first = shownIDs.first, let firstTop = layout.top(of: first), firstTop - inner - side >= 0 {
                topCenter = CGPoint(x: seen.midX, y: firstTop - inner - side / 2)
            }
        }
        var bottomCenter: CGPoint?
        if bottom != .none {
            if overAfter {
                bottomCenter = CGPoint(x: seen.midX, y: seen.midY)
            } else if layout.room.after + layout.trailingGap >= inner + side {
                bottomCenter = CGPoint(x: seen.midX, y: rowsEnd - layout.trailingGap + inner + side / 2)
            }
        }
        // More than a screen away: nothing is drawn (and nothing turns) until the reader nears it.
        let near = bounds.insetBy(dx: 0, dy: -bounds.height)
        if let center = topCenter, !near.contains(center) { topCenter = nil }
        if let center = bottomCenter, !near.contains(center) { bottomCenter = nil }
        edgeSpinners.set(.top, wait: top, center: topCenter, in: list)
        edgeSpinners.set(.bottom, wait: bottom, center: bottomCenter, in: list)
        edgeWaits = top != .none || bottom != .none
    }

    /// Whether turns before the first one shown are still to come, for a reader who asked for
    /// the chat's top (`ChatKeyboardDock.topIntent`): the page before it is asked for, unless one
    /// is being read or is waiting to go in.
    func readOlderForTop() -> Bool {
        guard olderForTop else { return false }
        if store.hasEarlierHistory, steadyWaitingTurns == 0 {
            // The turns the jump has passed go to disk before the next page is asked for: page
            // after page, there is no rest on the way for the spill to run in.
            if store.turns.count > 2 * AgentChatStore.windowTrigger, !Self.spillWaitsForAll { spillAroundReader(factor: 2) }
            store.loadEarlier()
        }
        return true
    }

    /// Whether a jump to the top still has turns to wait for (`readOlderForTop`, asking for none).
    var olderForTop: Bool {
        guard source.pagesHistory, loaded else { return false }
        // The chat's first page has no page before it, but the store holds its turns before the
        // list has taken them in, and they then wait for their layouts: the jump is over only
        // when the chat's first turn has a row.
        guard store.hasEarlierHistory else { return steadyWaitingTurns > 0 || !showsFirstTurn }
        return true
    }

    /// Whether the first turn the store holds has a row among the list's first few (a header or
    /// a pill may come before it).
    private var showsFirstTurn: Bool {
        guard let first = store.turns.first?.id else { return true }
        return shownIDs.prefix(6).contains { rows[$0]?.turnID == first }
    }

    /// The oldest turn with a row in the list.
    var oldestTurnShown: String? {
        for id in shownIDs { if let turn = rows[id]?.turnID { return turn } }
        return nil
    }

    /// The rows at the top get their layouts now, so a jump there meets rows already drawn.
    func prepareTop() {
        for id in shownIDs.prefix(Self.steadyPrimeRows) {
            guard let row = rows[id], lookup.eligible(row) else { continue }
            lookup.layouts.makeNow(row, revision: revisions[id] ?? 0, expanded: lookup.expanded(id))
        }
    }

    /// The first and last turns with a row on screen.
    func turnsOnScreen() -> (first: String, last: String)? {
        let visible = collectionView.indexPathsForVisibleItems.map(\.item)
        guard let low = visible.min(), let high = visible.max(), high < shownIDs.count,
              let first = rows[shownIDs[low]]?.turnID, let last = rows[shownIDs[high]]?.turnID else { return nil }
        return (first, last)
    }

    /// A reader over the room kept for turns not held (`ChatListLength`), where no row is on
    /// screen: the turn at the end of the list nearest them, which the pages coming toward them
    /// go in beside. The window is kept around it, so the pages read on the way to a far place
    /// do not all stay in memory.
    private func turnsBesideRoom() -> (first: String, last: String)? {
        guard length != nil, collectionView.indexPathsForVisibleItems.isEmpty else { return nil }
        let view = collectionView.bounds
        let above = view.maxY <= layout.room.before
        guard above || view.minY >= layout.contentHeight - layout.room.after,
              let id = (above ? shownIDs.first { $0 != "session-start" } : shownIDs.last), let turn = rows[id]?.turnID else { return nil }
        return (turn, turn)
    }

    /// Steady: a reader in the middle of a long history holds the turns around them. Past
    /// `factor` times the trigger on either side, the far turns go to disk (`spillNewer`,
    /// `spillOlder`); scrolling toward them reads them back a page at a time. At rest `factor`
    /// is 1; while the list moves it is 2, so a long fling stays bounded without a reload per page.
    func spillAroundReader(factor: Int = 1, keeping: Int? = nil) {
        guard steady != nil, source.pagesHistory, loaded, !surface.following, !surface.holdsTranscript,
              keeping != nil || Self.spillWaitsForAll ? steadyWaitingTurns == 0 && steadyWaitingBelow == 0 : true,
              let seen = turnsOnScreen() ?? turnsBesideRoom() else { return }
        let began = CACurrentMediaTime()
        defer { ChatPerfSignal.count("chat.spillMs", (CACurrentMediaTime() - began) * 1000) }
        let shown = store.shownTurns
        guard let first = shown.firstIndex(where: { $0.id == seen.first }),
              let last = shown.lastIndex(where: { $0.id == seen.last }) else { return }
        // Each side waits only for its own turns: a page waiting above for its heights does not
        // keep the turns far below the reader in memory (a jump to the top of a long chat on a
        // phone had a page waiting at every reload, and held every turn it passed).
        if keeping != nil || (steadyWaitingBelow == 0 && shown.endIndex - 1 - last > AgentChatStore.newerTrigger * factor) {
            store.spillNewer(below: seen.last, keeping: keeping ?? AgentChatStore.newerKeep)
        }
        let keepAbove = keeping ?? AgentChatStore.windowKeep
        if keeping != nil || (steadyWaitingTurns == 0 && first - shown.startIndex > AgentChatStore.windowTrigger * factor), first - keepAbove > shown.startIndex {
            store.spillOlder(keeping: 0, protecting: shown[first - keepAbove].id)
        }
    }

    /// A memory warning: every turn above the one the reader is on goes to disk.
    func relieveMemoryPressure() {
        guard source.pagesHistory else { return }
        if steady != nil, !surface.following {
            spillAroundReader(keeping: AgentChatStore.pressureKeep)
            steadyTrimLayouts(window: 60, always: true)
            return
        }
        let reading = surface.following ? nil
            : layout.firstRow(below: collectionView.contentOffset.y + collectionView.adjustedContentInset.top).flatMap { rows[$0.id]?.turnID }
        store.spillOlder(keeping: AgentChatStore.pressureKeep, protecting: reading)
        steadyTrimLayouts(window: 60, always: true)
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        cell.contentView.alpha = 1
    }

    // MARK: Native rows

    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        let ids = indexPaths.compactMap { dataSource.itemIdentifier(for: $0) }
        prepare(ids, urgent: true)
    }

    /// Lays out off the main thread the native rows among `ids` that have no layout yet.
    private func prepare(_ ids: [String], urgent: Bool) {
        let jobs = ids.compactMap { lookup.job(for: $0) }
        guard !jobs.isEmpty else { return }
        lookup.layouts.prepare(jobs, urgent: urgent) { [weak self] ready in self?.layoutsReady(ready) }
    }

    /// Native layouts landed: their turns' rows take the real heights.
    private func layoutsReady(_ ids: [String], hosted: Bool = false) {
        // Only the landed rows are weighed again (a turn can hold thousands of rows: a subagent's
        // transcript is one turn).
        var landed = false
        for id in ids {
            guard let row = rows[id] else { continue }
            reweigh.insert(id)
            reweighTurns.insert(row.turnID)
            landed = true
        }
        if landsWhole, loaded {
            // One reload for everything on its way, not one per batch: the turns that wait go in together.
            if landed, !wholeOwed {
                wholeOwed = true
                wholeSince = CACurrentMediaTime()
                // Whatever is still out then, the heights that landed go in after the hold.
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(Self.wholeHoldSeconds))
                    guard let self, self.wholeOwed else { return }
                    self.layoutsReady([])
                }
            }
            guard wholeOwed else { return }
            let out = wholeBatches > 0 || (steady?.waiting ?? 0) > 0
            if out, CACurrentMediaTime() - wholeSince < Self.wholeHoldSeconds { return }
            wholeOwed = false
            landed = true
        }
        guard landed, !layoutsLanding else { return }
        // Once for the layouts that land together: a page's rows come back in several batches, and a
        // reload for each in one frame cost that frame (one dropped per page of a fast fling).
        layoutsLanding = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutsLanding = false
            #if DEBUG
            self.reloadCause = hosted ? "measured" : "layouts"
            #endif
            self.reload()
        }
    }

    /// `whole`: one of the batches counted in `wholeBatches` came back.
    private func wholeBatchReady(_ ids: [String]) {
        wholeBatches = max(0, wholeBatches - 1)
        layoutsReady(ids)
    }

    /// Layouts landed and the reload that weighs them is on its way.
    private var layoutsLanding = false

    /// The controller laid out the transcript's frame (its own layout pass, before the collection
    /// view's): a new width lays the native rows out again. Never from inside the collection
    /// view's `layoutSubviews`, where a snapshot apply would re-enter its layout.
    func boundsMayHaveChanged() {
        environmentChanged()
    }

    /// The screen's side insets over the transcript (`ChatTranscriptLayout.sideInsets`, left and
    /// right only): a new band lays the rows out again at its width, as a new screen width does.
    func setSideInsets(left: CGFloat, right: CGFloat) {
        let insets = UIEdgeInsets(top: 0, left: left, bottom: 0, right: right)
        guard layout.sideInsets != insets else { return }
        let width = layout.columnWidth
        layout.sideInsets = insets
        if layout.columnWidth != width { environmentChanged() }
    }

    /// Text and Width's width: the column's cap (nil: the whole screen).
    func setColumnCap(_ cap: CGFloat?) {
        guard layout.columnCap != cap else { return }
        let width = layout.columnWidth
        layout.columnCap = cap
        // On a screen narrower than the cap the column keeps its width: nothing to measure again.
        guard layout.columnWidth != width else { return }
        keepingReader {
            layout.forgetHeights()
            environmentChanged()
        }
    }

    /// `devswitch.chat.relayoutHold` is `reader`: when every row is laid out again (a new text size,
    /// a new width), the reader's first row is back where it was on screen once the rows are in at
    /// their new heights. `none`: the reload holds the row it finds at the reader's offset after the
    /// old heights were forgotten (`ChatTranscriptLayout.forgetHeights` puts every row back at its
    /// estimate), which is another row, so the reader's own moved by what the rows above it were off.
    static var holdsReaderOnRelayout: Bool {
        #if DEBUG
        if let bench = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_RELAYOUT_HOLD"] { return bench == "reader" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.relayoutHold")) == "reader"
    }

    /// `devswitch.chat.readerClamp` at `live` (`ChatTranscriptController.clampsToLiveHeight`).
    static var clampsReaderToLiveHeight: Bool {
        #if DEBUG
        if let bench = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_READER_CLAMP"] { return bench == "live" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.readerClamp")) == "live"
    }

    /// The reader's first row and where it is on screen, while `keepingReader` lays the rows out again.
    private var heldReader: (id: String, y: CGFloat)?

    /// Where a relayout found the reader: the first row that starts on screen under the header and
    /// its place there, or, when one row fills the screen, that row and how far into it (`depth` of
    /// its height) the top edge is.
    private struct ReaderPlace {
        var id: String
        var y: CGFloat
        var depth: CGFloat?
    }

    /// The reader's place of the last relayout, kept until every row that relayout left in the list
    /// at an estimate has its height (`lateOut` is 0 after a reload): each reload until then holds
    /// this row, not whichever row the estimates put at the reader's offset.
    private var relayoutReader: ReaderPlace?
    /// The offset the hold last left the list at (`ChatTranscriptLayout.relayoutAdjust`).
    private var relayoutOffset: CGFloat = 0
    /// Rows the last reload left in the list at estimates (`steadyCommit`); unknown (`.max`) while
    /// a relayout's reload is owed.
    private var lateOut = 0
    #if DEBUG
    /// When the relayout's hold began, and the reloads that ran under it (`endRelayoutHold`'s line).
    private var relayoutBegan: CFTimeInterval = 0
    private var relayoutReloads = 0
    #endif

    /// Ends the hold a relayout began. DEBUG: one line for how long it lasted and what ended it.
    private func endRelayoutHold(_ why: String) {
        guard relayoutReader != nil else { return }
        relayoutReader = nil
        #if DEBUG
        let ms = (CACurrentMediaTime() - relayoutBegan) * 1000
        ChatPerfSignal.count("chat.relayoutHoldEnds")
        ChatPerfSignal.count("chat.relayoutHoldMs", ms)
        ChatPerfSignal.event("chat.relayoutHold", String(format: "why=%@ ms=%.0f reloads=%d", why, ms, relayoutReloads))
        #endif
    }

    /// `chat.relayoutHold` at `reader` as corrected on 2026-12-11 (a reader far above the newest
    /// rows): the rows around the reader get their heights in the relayout's own reload, and the
    /// reader's row is held until the list has every height for the new size. The bench turns the
    /// correction off for a control run (`CMUX_MOBILE_CHAT_BENCH_RELAYOUT_PLAIN=1`).
    static let holdsReaderThroughRelayout: Bool = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_RELAYOUT_PLAIN"] == "1" { return false }
        #endif
        return true
    }()

    /// Where the reader is now (`ReaderPlace`).
    private func readerPlace() -> ReaderPlace? {
        let rows = steadyAnchorRows()
        guard let first = rows.first else { return nil }
        let offset = collectionView.contentOffset.y
        let visibleTop = offset + collectionView.adjustedContentInset.top
        // The first row that starts under the header (the line the reader is on), as far down as
        // the hold has always looked for one.
        if let starts = rows.first(where: { $0.top >= visibleTop - 0.5 && $0.top < visibleTop + collectionView.bounds.height * 0.6 }) {
            return ReaderPlace(id: starts.id, y: starts.top - offset)
        }
        // None does: the reader is inside the row that fills the screen from above the header.
        guard let height = layout.height(of: first.id), height > 1 else { return ReaderPlace(id: first.id, y: first.top - offset) }
        return ReaderPlace(id: first.id, y: first.top - offset, depth: min(max((visibleTop - first.top) / height, 0), 1))
    }

    /// Where the held row's top belongs on screen now.
    private func readerY(_ place: ReaderPlace) -> CGFloat? {
        guard let depth = place.depth else { return place.y }
        return layout.height(of: place.id).map { collectionView.adjustedContentInset.top - depth * $0 }
    }

    /// Puts the reader's row back where the relayout found it.
    private func holdReaderPlace() {
        guard let place = relayoutReader, let top = layout.top(of: place.id), let y = readerY(place) else { return }
        let off = top - y - collectionView.contentOffset.y
        guard abs(off) > 0.5 else { return }
        collectionView.contentOffset.y += off
        ChatPerfSignal.count("chat.relayoutHeldPt", Double(abs(off)))
    }

    /// The row a relayout holds for the reader, first among the rows a reload keeps in place and at
    /// the top it belongs at. A reader who moved since (a scroll, a jump) is held where they are now.
    private func relayoutAnchor() -> [(id: String, top: CGFloat)] {
        guard var place = relayoutReader else { return [] }
        if surface.following {
            endRelayoutHold("following")
            return []
        }
        // Until the relayout's own reload has run the rows are at forgotten heights: the reader did not move.
        if heldReader == nil, lateOut != .max {
            guard let top = layout.top(of: place.id), let y = readerY(place) else {
                endRelayoutHold("gone")
                return []
            }
            if abs(top - collectionView.contentOffset.y - y) > 0.5 {
                guard let now = readerPlace() else {
                    endRelayoutHold("noplace")
                    return []
                }
                place = now
                relayoutReader = now
                #if DEBUG
                ChatShiftRecorder.cause("relayout reader moved \(now.id.suffix(6)) y\(Int(now.y))")
                #endif
            }
        }
        return [(place.id, collectionView.contentOffset.y + (readerY(place) ?? place.y))]
    }

    /// Runs `relayout` (every row laid out again) and puts the reader's first row back where it was.
    private func keepingReader(_ relayout: () -> Void) {
        guard heldReader == nil, Self.holdsReaderOnRelayout, steady != nil, loaded, !surface.following else {
            #if DEBUG
            ChatShiftRecorder.cause("relayout unheld n\(heldReader == nil ? 0 : 1) s\(steady == nil ? 0 : 1) l\(loaded ? 1 : 0) f\(surface.following ? 1 : 0)")
            #endif
            return relayout()
        }
        guard Self.holdsReaderThroughRelayout else { return keepingReaderOnce(relayout) }
        // A relayout inside another's hold (the size changed again before the late rows landed)
        // keeps the first one's place, unless the reader moved since.
        let place: ReaderPlace
        if let kept = relayoutReader, let top = layout.top(of: kept.id), let y = readerY(kept),
           abs(top - collectionView.contentOffset.y - y) <= 0.5 {
            place = kept
        } else if let now = readerPlace() {
            place = now
        } else {
            return relayout()
        }
        #if DEBUG
        if relayoutReader == nil {
            relayoutBegan = CACurrentMediaTime()
            relayoutReloads = 0
            ChatPerfSignal.count("chat.relayoutHolds")
        }
        #endif
        relayoutReader = place
        heldReader = (place.id, place.y)
        lateOut = .max
        #if DEBUG
        ChatShiftRecorder.cause("relayout hold \(place.id.suffix(6)) y\(Int(place.y)) d\(place.depth.map { String(format: "%.2f", Double($0)) } ?? "-")")
        #endif
        relayout()
        heldReader = nil
        holdReaderPlace()
        relayoutOffset = collectionView.contentOffset.y
        // The controller keeps a reader's offset inside the content height it last heard of, and at a
        // larger text size the reader's place can be past it: it hears the new height now.
        collectionView.layoutIfNeeded()
        holdReaderPlace()
        relayoutOffset = collectionView.contentOffset.y
        #if DEBUG
        ChatShiftRecorder.cause("relayout held late\(lateOut == .max ? -1 : lateOut)")
        #endif
        if lateOut == 0 { endRelayoutHold("measured") }
        #if DEBUG
        // The bench's plant: the reader's row left 37 pt from its place, for the watch to report.
        if ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_RELAYOUT_PLANT"] == "1" { collectionView.contentOffset.y += 37 }
        #endif
    }

    /// `keepingReader` as it first shipped (the bench's control): the reader's row is put back once,
    /// after the relayout's reload, and every later reload holds the row it finds at the reader's offset.
    private func keepingReaderOnce(_ relayout: () -> Void) {
        // The first row that starts under the header (the line the reader is on); a row that fills
        // the screen from above it otherwise.
        let rows = steadyAnchorRows()
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let starts = rows.first { $0.top >= visibleTop - 0.5 && $0.top < visibleTop + collectionView.bounds.height * 0.6 }
        guard let first = starts ?? rows.first else { return relayout() }
        heldReader = (first.id, first.top - collectionView.contentOffset.y)
        #if DEBUG
        ChatShiftRecorder.cause("relayout once \(first.id.suffix(6)) y\(Int(first.top - collectionView.contentOffset.y)) \(starts == nil ? "fills" : "starts")")
        #endif
        relayout()
        if let held = heldReader, let top = layout.top(of: held.id) {
            let off = top - held.y - collectionView.contentOffset.y
            if abs(off) > 0.5 {
                collectionView.contentOffset.y += off
                ChatPerfSignal.count("chat.relayoutHeldPt", Double(abs(off)))
            }
            #if DEBUG
            ChatShiftRecorder.cause("relayout once off\(Int(off)) top\(Int(top)) at\(Int(collectionView.contentOffset.y))")
            #endif
        } else {
            #if DEBUG
            ChatShiftRecorder.cause("relayout once row gone")
            #endif
        }
        heldReader = nil
        // The controller keeps a reader's offset inside the content height it last heard of, and at a
        // larger text size the reader's place can be past it: it hears the new height now.
        collectionView.layoutIfNeeded()
    }

    private func environmentChanged() {
        let width = layout.columnWidth - 40
        guard width > 0 else { return }
        let environment = ChatNativeEnvironment(width: width, category: collectionView.traitCollection.preferredContentSizeCategory,
                                                wrapCode: CmuxMobilePreferences.wrapCode())
        guard environment != lookup.layouts.environment else { return }
        // Native rows are laid out again for the new environment. Chosen before it is installed
        // (at an accessibility size no row is native any more), and with the rows whose cell type
        // the new environment changes (native to SwiftUI and back), which `reload` reloads.
        keepingReader {
            let wereNative = shownIDs.filter { lookup.isNativeCandidate($0) }
            lookup.layouts.environment = environment
            // Another width, text size or wrap setting: no picture kept is of a row as it now stands. They go now,
            // and the rows around the reader are asked for again when this change's reload ends.
            lookup.pictures?.reset()
            picturesRows = (0, nil, nil)
            steady?.reset()
            keptHosted = [:]
            shownTurns = [:]
            #if DEBUG
            if tailBase != nil { ChatPerfSignal.count("chat.tailEnvWhole") }
            #endif
            tailBase = nil
            forced.formUnion(wereNative)
            forced.formUnion(lookup.shownNative.compactMap { id, native in native != lookup.isNativeCandidate(id) ? id : nil })
            reload()
        }
    }

    /// Whether the row is drawn natively (its layout can be made here).
    func canLayOut(_ id: String) -> Bool {
        rows[id].map { lookup.eligible($0) } ?? false
    }

    /// Find in Chat: the row's real height before a scroll to it. A row far from the reader
    /// may still wait for its off-main layout, and a reveal by its estimate lands off the match.
    func layOutNow(_ id: String) {
        guard let row = rows[id], lookup.eligible(row) else { return }
        let revision = revisions[id] ?? 0
        let open = lookup.expanded(id)
        guard !lookup.layouts.has(id, revision: revision, expanded: open) else { return }
        guard lookup.layouts.makeNow(row, revision: revision, expanded: open) != nil else { return }
        shownTurns[row.turnID] = nil
        tailBase = nil
        reload()
    }

    /// "Show all N lines" on a native code card.
    private func showAll(_ id: String) {
        surface.disclosures.set("code-\(id)", true)
        if let row = rows[id] { shownTurns[row.turnID] = nil }
        tailBase = nil
        forced.insert(id)
        reload()
    }

    // MARK: Store changes

    /// Watches what the rows are built from; a change reloads at the end of this turn of the
    /// main queue (the store applies streamed text once per frame, so this is once per frame).
    /// The surface's held refresh last applied.
    private var appliedHeldRefresh = 0

    private func observe() {
        let store = store
        let surface = surface
        let source = source
        withObservationTracking {
            _ = source.turns()
            _ = source.frame()
            _ = store.pendingPermission?.request.id
            _ = store.pendingQuestion?.id
            _ = surface.permissionBarHidden
            _ = store.diffs.version
            _ = surface.holdsTranscript
            _ = surface.heldRefresh
            _ = surface.pageOffScreen
            _ = surface.disclosures.revision
            _ = surface.find?.currentBlock
            _ = store.hasEarlierHistory
            _ = store.newerOnDisk
            _ = store.onFirstPage
            _ = store.startLabels
            _ = DiffViewedStore.shared.isViewed(Self.viewedProbe)
        } onChange: { [weak self, weak store, weak surface, changes = storeChanges] in
            changes.note()
            // Called before the change lands: rebuild once it has, later in this turn.
            // Weak: the store's and surface's registrars hold this until a change, and a
            // closed chat's never comes.
            Task { @MainActor [weak self, weak store, weak surface] in
                guard let self, let store, let surface, self.store === store else { return }
                #if DEBUG
                if Self.watchesAllChanges { self.watchForStaleFrames() }
                #endif
                self.observe()
                // Held (the page is a card on the tab grid): no reload per token;
                // the release or a held refresh reloads once with what arrived.
                if surface.holdsTranscript, surface.heldRefresh == self.appliedHeldRefresh {
                    surface.noteHeldChange()
                    return
                }
                // Off screen (a tab beside the one on screen): no reload at all; what arrived goes
                // in together when the page is shown (`showAfterOffScreen`).
                if surface.pageOffScreen {
                    self.catchUpOffScreen()
                    return
                }
                self.wakeFromOffScreen()
                self.offScreenPending = false
                self.appliedHeldRefresh = surface.heldRefresh
                #if DEBUG
                self.reloadCause = "store"
                #endif
                self.reload()
            }
        }
        observedAtChange = storeChanges.value
    }

    /// A change arrived while the page was off screen and is not in the rows yet.
    private var offScreenPending = false
    /// The reload that brings an off-screen page up to date: the running answer shows in full.
    private var showingAfterOffScreen = false

    /// The page is shown again (a swipe starts toward it, a strip tap, the dock, its tab made the
    /// active one): everything that arrived while it was off screen goes in now, in the update that
    /// shows it and with no animation, so its first frame is the chat as it is and nothing in it
    /// moves after. The list keeps the store's window again.
    private func showAfterOffScreen() {
        wakeFromOffScreen()
        guard offScreenPending else { return }
        offScreenPending = false
        appliedHeldRefresh = surface.heldRefresh
        ChatPerfSignal.count("chat.offScreenShown")
        let began = CACurrentMediaTime()
        showingAfterOffScreen = true
        defer { showingAfterOffScreen = false }
        // Whole turns came while it was away, and the reader follows the newest: the list opens on
        // them as a chat opened now does, its newest screens measured before they go in. Put in
        // beside the rows it had, a long absence's rows went in past what one update measures
        // (2 minutes of a fast stream: 791 rows in at estimated heights, resized on screen after).
        let reopens = source.pagesHistory && steady != nil && loaded && surface.following
            && store.turns.last.map { !committedTurns.contains($0.id) } == true
        UIView.performWithoutAnimation {
            if reopens {
                ChatPerfSignal.count("chat.offScreenReopened")
                topJump = nil
                seekLands = false
                layout.room = (0, 0)
                forgetRows()
                onReopen?()
            }
            reload()
            collectionView.layoutIfNeeded()
        }
        ChatPerfSignal.count("chat.offScreenShownMs", (CACurrentMediaTime() - began) * 1000)
    }

    /// The page went off screen: the list stops following the stream, and the store keeps its own
    /// window from here (`AgentChatStore.rests`), around the turns the reader was on.
    private func restOffScreen() {
        guard source.pagesHistory, !restsOffScreen else { return }
        restsOffScreen = true
        if surface.following {
            store.rests(self, window: .newest)
        } else if steady != nil, loaded, let seen = turnsOnScreen() ?? turnsBesideRoom() {
            store.rests(self, window: .around(first: seen.first, last: seen.last))
        } else {
            store.rests(self, window: .all)
        }
    }

    private var restsOffScreen = false
    /// The list opens again on the newest turns (`showAfterOffScreen`): its controller places it anew.
    var onReopen: (() -> Void)?

    /// On screen again: this list keeps the store's window, as before it rested.
    private func wakeFromOffScreen() {
        guard restsOffScreen else { return }
        restsOffScreen = false
        store.wakes(self)
    }

    /// A change arrived while the page is off screen: nothing is done with it until the page shows.
    private func catchUpOffScreen() {
        restOffScreen()
        if !offScreenPending { ChatPerfSignal.count("chat.offScreenHeld") }
        offScreenPending = true
        #if DEBUG
        watchForStaleFrames()
        #endif
    }

    #if DEBUG
    /// Measurement only (the developer performance dashboard, `CMUX_MOBILE_PERF_DASHBOARD`): from
    /// the moment the page goes off screen until it is shown and current again, every frame
    /// compares the store's revision (`AgentChatStore.revision`, bumped on every streamed change)
    /// with the one this list last reloaded from, and checks whether any part of the list is on
    /// screen as drawn (its presentation layer). `chat.staleFrames` must stay 0: a frame counted
    /// there drew live rows from before the store's newest change.
    private var staleWatch: CADisplayLink?
    private var appliedRevision = 0
    private static let watchesStaleFrames = ProcessInfo.processInfo.environment["CMUX_MOBILE_PERF_DASHBOARD"] != nil
    /// `CMUX_MOBILE_STALE_WATCH=all`: the watch also runs after every change of a page on screen, so a run
    /// of a build that never rests its list off screen (the control) is counted by the same rule.
    private static let watchesAllChanges = watchesStaleFrames && ProcessInfo.processInfo.environment["CMUX_MOBILE_STALE_WATCH"] == "all"

    private func watchForStaleFrames() {
        guard Self.watchesStaleFrames, staleWatch == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(staleFrame))
        link.add(to: .main, forMode: .common)
        staleWatch = link
    }

    private var listIsDrawnOnScreen: Bool {
        guard let window = collectionView.window, let drawn = collectionView.layer.presentation(),
              let screen = window.layer.presentation() else { return false }
        let seen = drawn.convert(drawn.bounds, to: screen).intersection(screen.bounds)
        return !seen.isNull && seen.width > 1 && seen.height > 1
    }

    @objc private func staleFrame() {
        let behind = appliedRevision != store.revision
        if !surface.pageOffScreen, !behind, !offScreenPending {
            staleWatch?.invalidate()
            staleWatch = nil
            return
        }
        ChatPerfSignal.count("chat.staleChecked")
        if behind { ChatPerfSignal.count("chat.staleBehind") }
        guard behind, listIsDrawnOnScreen else { return }
        ChatPerfSignal.count("chat.staleOnScreen")
        // A change the store took in this turn of the run loop reloads the list later in the same
        // turn, before the frame is drawn: stale only if it is still behind after that.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.appliedRevision != self.store.revision, self.listIsDrawnOnScreen else { return }
            ChatPerfSignal.count("chat.staleFrames")
            ChatPerfSignal.event("chat.stale", "behind \(self.store.revision &- self.appliedRevision) offScreen \(self.surface.pageOffScreen)")
        }
    }
    #endif

    /// Any file: reading whether it is viewed observes every viewed mark.
    private static let viewedProbe = DiffFile(path: "", status: .modified, lines: [], hasFullContext: false)
    private var shownDisclosures = -1

    func reload() {
        reloadNow(tails: Self.reloadsTail)
        #if DEBUG
        if Self.checksReload >= 3, tailed {
            tailsSinceCheck += 1
            if tailsSinceCheck >= Self.checksReload {
                tailsSinceCheck = 0
                checkReload()
            }
        } else if Self.checksReload == 2 || (Self.checksReload == 1 && tailed) {
            checkReload()
        }
        #endif
    }

    /// `checking`: the reload check's whole path, which keeps what the next tail reload needs.
    private func reloadNow(tails: Bool, checking: Bool = false) {
        // Taken: a reload that ends early, or does not set it again, leaves the next one whole.
        let tailFrom = tailBase
        tailBase = nil
        tailed = false
        #if DEBUG
        if !checking { checkTailRows = nil }
        #endif
        lateRows = 0
        if waitsForWidth, lookup.layouts.environment == nil { return }
        // Steady: no row has a height before the list has a width.
        if steady != nil, lookup.layouts.environment == nil { return }
        // The app's indicator sent the list to a place among the turns on disk: the rows on screen
        // stay until the page there is read (the store's next change reloads with it).
        if placePursues { return pursuePlace() }
        if placeSeeks, store.isSeeking { return }
        ChatPerfSignal.count("chat.reloads")
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("list.reload", openMark) }
        #if DEBUG
        // The page landing ledger: what this reload cost the main thread, if a landing caused it.
        let landCpu = ChatPerfSignal.cpuMs()
        let landBefore = (waited: steadyWaitingTurns + steadyWaitingBelow, measures: steady?.measures ?? 0,
                          madeNow: lookup.layouts.madeNow, applies: snapshotApplies, loaded: loaded && !shownIDs.isEmpty, cause: reloadCause)
        reloadCause = "other"
        landEntered = 0
        defer {
            noteLandingReload(cpuStart: landCpu, waited: landBefore.waited, measures: landBefore.measures, madeNow: landBefore.madeNow,
                              applies: landBefore.applies, wasLoaded: landBefore.loaded, cause: landBefore.cause)
        }
        #endif
        let reloadStart = ContinuousClock.now
        let cpuStart = Self.cpuMs()
        let wasReloading = reloading
        reloading = true
        defer { reloading = wasReloading }
        // Rows that came into the list around the reader (a page landed) have their text drawn at once.
        defer {
            if lookup.pictures != nil, !wasReloading,
               picturesRows != (layout.items.count, layout.items.first?.id, layout.items.last?.id) || picturesMissing.contains(where: { lookup.pictureReady($0) }) {
                picturesAhead(again: true)
            }
        }
        defer {
            let spent = reloadStart.duration(to: .now)
            reloadTime += spent
            ChatPerfSignal.count("chat.reloadMs", Double(spent.components.seconds) * 1000 + Double(spent.components.attoseconds) / 1e15)
            if Self.countsCPU { ChatPerfSignal.count("chat.reloadCpuMs", Self.cpuMs() - cpuStart) }
        }
        // A disclosure opened or closed, or a file was marked viewed: shown rows may change
        // their cell type or their drawing.
        let disclosures = surface.disclosures.revision
        let disclosuresSame = disclosures == shownDisclosures
        if disclosures != shownDisclosures {
            if shownDisclosures >= 0 {
                shownTurns = [:]
                // Only the native rows the change redraws: one whose cell type changes (an open tool
                // row is SwiftUI) or whose disclosures changed (`ChatRowLookup.fold`). Reconfiguring
                // every native row on screen redrew the rows below a tapped line too, whose labels
                // draw asynchronously: while the disclosure's spring moved them, each showed its old
                // drawing at its old place for a frame, a doubled answer under an opening tool row.
                for (id, native) in lookup.shownNative {
                    guard let row = rows[id] else { continue }
                    if lookup.eligible(row) != native || layout.shownState(of: id)?.fold != lookup.fold(row) { forced.insert(id) }
                }
            }
            shownDisclosures = disclosures
        }
        // Find in Chat's current match moved: the rows losing and taking the mark draw again.
        let marked = surface.find?.currentBlock.map(Self.rowID(findBlock:))
        if marked != lookup.findMarked {
            for id in [lookup.findMarked, marked].compactMap(\.self) where rows[id] != nil { forced.insert(id) }
            lookup.findMarked = marked
        }
        // Edited-files cards on screen whose viewed marks changed (a file marked in Changes).
        for (id, native) in lookup.shownNative where native {
            guard let row = rows[id], case .editedFiles(let changes) = row.kind else { continue }
            if lookup.viewedShown[id] != ChatNativeRowActions.viewed(changes) { forced.insert(id) }
        }
        // A reader back on the newest turn (a prompt sent, a chat opened again) with newer turns
        // on disk: the window they were reading becomes older history (`collapseToNewest`).
        if source.pagesHistory, surface.following, store.hasNewerHistory { store.collapseToNewest() }
        // Jump to top is reading the chat's first page off disk: the rows the reader left stay
        // until it lands, so the page changes once and never shows empty.
        if source.pagesHistory, store.hasNewerHistory, store.isLoadingNewer, store.shownTurns.isEmpty { return }
        #if DEBUG
        appliedRevision = store.revision
        #endif
        var turns = source.turns()
        // A seek's page or the chat's first page is about to open the list: its first turns go in
        // at once, so their cards are waited for first (briefly; the rows on screen stay).
        if steady != nil, loaded, seekLands || topJump != nil, !store.isSeeking, landHolds(turns) { return }
        landWaitBegan = nil
        // The page that was made ready is in (or never came): its rows are the chat's own now.
        if !stagedTurns.isEmpty, turns.first.map({ stagedTurns.contains($0.id) }) ?? false
            || turns.last.map({ stagedTurns.contains($0.id) }) ?? false || CACurrentMediaTime() > stagedUntil {
            stagedTurns = []
            stagedRows = []
            builder.ahead = []
        }
        // The running answer trails the stream at an even pace; anything not live shows in full.
        // The pace changes the last turn alone (`ChatStreamPace.present`).
        var shownLast: AgentTurn?
        if let pace {
            let instant = !loaded || surface.holdsTranscript || surface.pageOffScreen || showingAfterOffScreen
                || store.lastChangeWasReplay || store.isLoadingHistory || ChatStreamPace.reducesMotion
            #if DEBUG
            // The reload check builds from the turn its reload showed. Asked a second time in one reload
            // the pace has moved on: an answer that is all out behind a newer one is let go by the first
            // call, and the second starts the newer one at its first word (`chat.paceTwiceDiffers`).
            if checking, !Self.checkAsksPaceAgain {
                shownLast = checkShown
            } else {
                shownLast = pace.presentLast(turns.last, instant: instant)
                if checking {
                    // The check as it first was: did the second ask give another turn?
                    if shownLast != checkShown {
                        ChatPerfSignal.count("chat.paceSecondDiffered")
                        checkSecond = "second ask gave \(Self.checkNote(shownLast)); the reload had \(Self.checkNote(checkShown))"
                    }
                } else if Self.checksReload > 0 {
                    checkShown = shownLast
                    checkRelease = pace.lastRelease
                    checkSecond = nil
                }
            }
            #else
            shownLast = pace.presentLast(turns.last, instant: instant)
            #endif
        }
        let wrap = CmuxMobilePreferences.wrapCode()
        // The last turn alone (`reloadsTail`): `turns` stay the store's, and no other turn is read.
        var tail: TailPlan?
        builder.keepsTail = (tails || checking) && steady != nil
        #if DEBUG
        builder.debugPlantContext = Self.plantsContext && Self.plantAt > 0 && tailReloads + 1 == Self.plantAt && tails
        #endif
        if tails, disclosuresSame, let tailFrom { tail = tailPlan(tailFrom, turns: turns, shownLast: shownLast, wrap: wrap) }
        #if DEBUG
        builder.debugPlantContext = false
        #endif
        #if DEBUG
        // A disclosure changed (a tapped "Worked for" line, a tool row): this reload is whole.
        if tails, !disclosuresSame, tailFrom != nil { ChatPerfSignal.count("chat.tailFoldWhole") }
        #endif
        if tail == nil, let shownLast { turns[turns.count - 1] = shownLast }
        if tail != nil {
            tailed = true
            ChatPerfSignal.count("chat.reloadTail")
        }
        // While newer turns are on disk the list ends before the newest ones, and so before their asks.
        let endsEarly = source.pagesHistory && store.hasNewerHistory
        let buildStart = CACurrentMediaTime()
        let cpuBuild = Self.cpuMs()
        if Self.countsCPU { ChatPerfSignal.count("chat.preCpuMs", cpuBuild - cpuStart) }
        var built: [ChatTurnRows]
        if let tail {
            built = [tail.rows]
            #if DEBUG
            if Self.plantAt > 0 {
                tailReloads += 1
                if tailReloads == Self.plantAt, Self.plantsContext {
                    checkPlanted = "a wrong fact about the turn before"
                    ChatPerfSignal.count("chat.reloadPlanted")
                } else if tailReloads == Self.plantAt, let at = built[0].rows.indices.last {
                    built[0].rows[at].kind = .working(label: "planted", since: nil)
                    checkPlanted = built[0].rows[at].id
                    ChatPerfSignal.count("chat.reloadPlanted")
                }
            }
            if Self.checksReload > 0 { checkTailRows = built[0].rows }
            #endif
        } else {
            built = builder.build(turns: turns, pendingPermission: endsEarly ? nil : store.pendingPermission,
                                  askOpen: !endsEarly && (store.pendingPermission != nil || store.pendingQuestion != nil),
                                  permissionBarHidden: surface.permissionBarHidden,
                                  earlierHistory: source.pagesHistory && store.hasEarlierHistory,
                                  startLabels: store.startLabels, stamp: builder.keepsTail ? disclosures : nil,
                                  folds: { [disclosures = surface.disclosures] in disclosures.isOpen($0) })
            #if DEBUG
            if checking, let was = checkTailRows, let lastID = turns.last?.id {
                // The check's own build of the last turn from nothing, with the whole path's arguments: its
                // rows against the rows the tail reload built, by value. (The list keeps a turn's rows while
                // its build's generation stands, so a wrong row at the same generation went unseen.)
                builder.debugForget(lastID)
                let fresh: [ChatTurnRows] = builder.build(turns: turns, pendingPermission: endsEarly ? nil : store.pendingPermission,
                                  askOpen: !endsEarly && (store.pendingPermission != nil || store.pendingQuestion != nil),
                                  permissionBarHidden: surface.permissionBarHidden,
                                  earlierHistory: source.pagesHistory && store.hasEarlierHistory,
                                  startLabels: store.startLabels, stamp: builder.keepsTail ? disclosures : nil,
                                  folds: { [disclosures = surface.disclosures] in disclosures.isOpen($0) })
                checkForced = 1
                ChatPerfSignal.count("chat.reloadRowsChecked")
                let now: [ChatRow] = fresh.last?.rows ?? []
                if now != was {
                    let at: Int = was.indices.first { $0 >= now.count || was[$0] != now[$0] } ?? min(was.count, now.count)
                    let wasRow: ChatRow? = at < was.count ? was[at] : nil
                    let nowRow: ChatRow? = at < now.count ? now[at] : nil
                    let wasKind: String = wasRow?.costKind ?? "none"
                    let nowKind: String = nowRow?.costKind ?? "none"
                    let wasSize: Int = wasRow.map { String(describing: $0.kind).count } ?? -1
                    let nowSize: Int = nowRow.map { String(describing: $0.kind).count } ?? -1
                    let id: String = wasRow?.id ?? nowRow?.id ?? "?"
                    checkRowsApart = "row \(at) of the last turn's \(was.count) (built again: \(now.count)) kind \(wasKind)->\(nowKind) size \(wasSize)->\(nowSize) id \(id)"
                }
            }
            #endif
        }
        builtAtChange = observedAtChange == storeChanges.value ? observedAtChange : nil
        ChatPerfSignal.count("chat.rowsMs", (CACurrentMediaTime() - buildStart) * 1000)
        if Self.countsCPU { ChatPerfSignal.count("chat.rowsCpuMs", Self.cpuMs() - cpuBuild) }
        // The last turn before the turns on disk waits for the page after it: what it shows depends
        // on the turn that follows (a tagged ask is a card only with the reply that answered it,
        // the last turn has Retry), so shown alone it changed height under the reader when that
        // page went in (150 pt, at the end of a seek's page).
        if tail == nil, endsEarly, built.count > 1 { built.removeLast() }
        // A subagent transcript: its parent's pill first, its state last (each its own "turn",
        // kept while its content is the same).
        if tail == nil, let frame = source.frame() {
            if let parent = frame.parent {
                let pill = ChatRow(id: "subagent-of", turnID: "subagent-of", kind: .subagentOf(parent), gap: 0)
                built.insert(ChatTurnRows(turnID: pill.turnID, rows: [pill], generation: Self.frameGeneration(pill)), at: 0)
            }
            let footer = ChatRow(id: "subagent-footer", turnID: "subagent-footer", kind: .subagentFooter(frame.footer), gap: 18)
            built.append(ChatTurnRows(turnID: footer.turnID, rows: [footer], generation: Self.frameGeneration(footer)))
        }
        var ids: [String] = []
        var seen: Set<String> = []
        var changed: [String] = []
        // Rows weighed in full this reload (new, changed or re-laid out): the warm-up's offers.
        var weighed: [String] = []
        var items: [ChatTranscriptLayout.Item] = []
        if tail == nil {
            ids.reserveCapacity(shownIDs.count + 4)
            items.reserveCapacity(shownIDs.count + 4)
        }
        let width = max(layout.columnWidth - 40, 100)
        if lookup.layouts.environment?.wrapCode != wrap, lookup.layouts.environment != nil {
            environmentChanged()
            return
        }
        // Laid out now, on the main thread: rows the reader sees first (the newest, on open)
        // and the streaming answer's changed block. Everything else is laid out off the main thread.
        let runningTurn = pace?.trailingTurn ?? source.runningTurn()
        // A reader scrolled up off the streaming answer: its changed rows are laid out when they come
        // into view (prefetch, or the cell's own dequeue), not on the main thread for every token.
        // "Into view" is four screens either side of what they see: a fling comes down on the answer
        // faster than a cell is made, and a row first laid out as it showed grew under the reader
        // (a tool line with a call running, 34 pt, at the end of a fling to the bottom).
        let near = collectionView.bounds.insetBy(dx: 0, dy: -4 * max(collectionView.bounds.height, 1))
        if let runningTurn { lastRunningTurn = runningTurn }
        // The turn that ran last, ended: with `devswitch.chat.streamEnd` `ahead`, the rows it left
        // unmeasured far from the reader are laid out off the main thread, not in this reload.
        let endedTurn = runningTurn == nil && lastRunningTurn != nil && Self.streamEndsAhead ? lastRunningTurn : nil
        func streamsOffScreen(_ row: ChatRow) -> Bool {
            guard loaded, !surface.following, row.turnID == runningTurn || (endedTurn != nil && row.turnID == endedTurn) else { return false }
            // A row not in the list yet goes in at its end.
            let top = layout.top(of: row.id) ?? layout.contentHeight
            let bottom = top + (layout.height(of: row.id) ?? 0)
            return bottom < near.minY || top > near.maxY
        }
        var missing: [String] = []
        // The newest rows on the first reload with a width: laid out as their revision is set below.
        var prime = Set<String>()
        // Older turns that arrived above the rows shown (a page read ahead as the reader scrolls
        // up) go in once their native rows are laid out off the main thread, at their real
        // heights: rows put in at estimates and resized after moved the content under a fling.
        // Each turn is held once at most; any later reload shows it as it is.
        var holdable = Set<String>()
        // Steady: the turns in order; which of them are in the list is settled after they are weighed.
        var staged: [String] = []
        if steady == nil, loaded, lookup.layouts.environment != nil, let top = shownIDs.first.flatMap({ rows[$0]?.turnID }),
           let topIndex = built.firstIndex(where: { $0.turnID == top }) {
            for turn in built[..<topIndex] where heldOnce.insert(turn.turnID).inserted { holdable.insert(turn.turnID) }
        }
        var heldRows: [String] = []
        var heldMissing: [String] = []
        if !primed, lookup.layouts.environment != nil {
            primed = true
            for turn in built.reversed() where prime.count < 24 && opensOnNewest() {
                for row in turn.rows.reversed() where prime.count < 24 && lookup.eligible(row) { prime.insert(row.id) }
            }
        }
        // The running answer's last block (`tailsAhead`), among its turn's last rows.
        var tailID: String?
        if Self.tailsAhead, let runningTurn, let running = built.last, running.turnID == runningTurn {
            tailID = running.rows.suffix(3).last(where: { if case .block = $0.kind { return true } else { return false } })?.id
        }
        if let ahead = tailAhead, ahead.id != tailID { tailAhead = nil }
        var tailLanded: (id: String, layout: ChatNativeLayout?, pictures: [ChatTextPicture?]?, look: Int?)?
        for turn in built {
            if !reweighTurns.contains(turn.turnID), let shown = shownTurns[turn.turnID], shown.generation == turn.generation,
               !shown.ids.contains(where: seen.contains) {
                seen.formUnion(shown.ids)
                if steady != nil {
                    staged.append(turn.turnID)
                } else {
                    ids += shown.ids
                    items += shown.items
                }
                continue
            }
            var turnIDs: [String] = []
            var turnItems: [ChatTranscriptLayout.Item] = []
            var turnRows: [ChatRow] = []
            var turnUnready: Set<String> = []
            turnIDs.reserveCapacity(turn.rows.count)
            turnItems.reserveCapacity(turn.rows.count)
            turnRows.reserveCapacity(turn.rows.count)
            // The turn as last shown: a row at the same place with the same content keeps its
            // layout item (a streamed token changes the answer's last block, not the ones above it).
            let previous = shownTurns[turn.turnID]
            for (position, var row) in turn.rows.enumerated() {
                // Ids are unique by construction; a repeat from a misbehaving source still
                // must not reach the snapshot (a duplicate identifier traps).
                if !seen.insert(row.id).inserted {
                    var n = 2
                    while seen.contains("\(row.id)~\(n)") { n += 1 }
                    row.id = "\(row.id)~\(n)"
                    seen.insert(row.id)
                }
                if row.id == tailID, let previous, position < previous.rows.count, previous.ids[position] == row.id,
                   let shown = rows[row.id], shown != row, previous.rows[position] == shown,
                   !forced.contains(row.id), !prime.contains(row.id), !reweigh.contains(row.id),
                   Self.tailIsLong(row), lookup.eligible(row), !streamsOffScreen(row),
                   lookup.layouts.has(row.id, revision: revisions[row.id] ?? 0, expanded: lookup.expanded(row.id)) {
                    let open = lookup.expanded(row.id)
                    if let ahead = tailAhead, ahead.id == row.id, ahead.landed, ahead.expanded == open,
                       ahead.environment == lookup.layouts.environment {
                        // The text laid out ahead shows now; the newer text the stream has since
                        // brought starts its own layout.
                        tailAhead = nil
                        if ahead.row != row { _ = layTailAhead(row, expanded: open) }
                        if ahead.row != shown {
                            tailLanded = (ahead.row.id, ahead.layout, ahead.pictures, ahead.look)
                            row = ahead.row
                        }
                    } else if (tailAhead.map { $0.id == row.id && $0.expanded == open && !$0.landed } ?? false) || layTailAhead(row, expanded: open) {
                        // Its layout is on its way: the row stays as it is shown.
                        turnIDs.append(row.id)
                        turnItems.append(previous.items[position])
                        turnRows.append(shown)
                        if previous.unready.contains(row.id) { turnUnready.insert(row.id) }
                        ChatPerfSignal.count("chat.tailHeld")
                        continue
                    }
                }
                if let previous, position < previous.rows.count, previous.ids[position] == row.id, previous.rows[position] == row,
                   rows[row.id] == row, !forced.contains(row.id), !prime.contains(row.id), !reweigh.contains(row.id) {
                    turnIDs.append(row.id)
                    turnItems.append(previous.items[position])
                    turnRows.append(row)
                    if previous.unready.contains(row.id) { turnUnready.insert(row.id) }
                    continue
                }
                rowsWeighed += 1
                weighed.append(row.id)
                if rows[row.id] != row {
                    let isNew = rows[row.id] == nil
                    if !isNew { changed.append(row.id) }
                    // On the lookup itself: through this list's `rows` and `revisions` (a get and a
                    // set) each write copied the whole dictionary, once per row of a page that came
                    // back from disk: 1 s of a 20,000 pt/s fling through 600 turns (the scroll bench).
                    lookup.revisions.bump(row.id)
                    lookup.rows[row.id] = row
                    if let landed = tailLanded, landed.id == row.id {
                        tailLanded = nil
                        lookup.layouts.install(row.id, revision: revisions[row.id] ?? 0, expanded: lookup.expanded(row.id), layout: landed.layout)
                        ChatPerfSignal.count("chat.tailAhead")
                        if let made = landed.pictures, let key = lookup.pictureKey(row.id), key.look == landed.look {
                            lookup.pictures?.keep(made, at: key, dropping: tailPictures?.id == key.id ? tailPictures : nil)
                            tailPictures = key
                        }
                    } else if tailAhead?.id == row.id {
                        // Laid out here (forced, weighed again, the reader away): a layout of
                        // older text on its way is dropped, never shown over this one.
                        tailAhead = nil
                    }
                    if loaded, isNew, !store.isReplayed(Self.storeID(row)) { fadeIn.insert(row.id) }
                    if loaded, row.turnID == runningTurn, lookup.eligible(row), !streamsOffScreen(row) {
                        lookup.layouts.makeNow(row, revision: revisions[row.id] ?? 0, expanded: lookup.expanded(row.id))
                    }
                }
                if prime.contains(row.id) {
                    lookup.layouts.makeNow(row, revision: revisions[row.id] ?? 0, expanded: lookup.expanded(row.id))
                }
                if forced.remove(row.id) != nil, !changed.contains(row.id) { changed.append(row.id) }
                let revision = revisions[row.id] ?? 0
                let fold = lookup.fold(row)
                var estimate = row.estimatedHeight(width: width)
                var exact = false
                if let steady {
                    let hosted = steadyHosted(row, revision: revision)
                    let state = ChatSteadyHeights.State(revision: revision, fold: fold, hosted: hosted)
                    if hosted {
                        if let known = steady.height(row.id, state) {
                            estimate = known
                            layout.seed(row.id, revision: revision, fold: fold, height: known, width: layout.columnWidth)
                        } else if landsWhole, let kept = keptHeight(row, fold: fold) {
                            // Measured before its page went to disk, and it shows the same now.
                            steady.note(row.id, state, height: kept)
                            estimate = kept
                            layout.seed(row.id, revision: revision, fold: fold, height: kept, width: layout.columnWidth)
                        } else {
                            turnUnready.insert(row.id)
                        }
                    } else if let native = lookup.layouts.height(row.id, revision: revision, expanded: lookup.expanded(row.id)) {
                        estimate = native
                        exact = true
                        steady.note(row.id, state, height: native)
                    } else if let known = steady.height(row.id, state) {
                        // Its layout was let go (a row far from the reader); its height holds.
                        estimate = known
                        exact = true
                    } else {
                        turnUnready.insert(row.id)
                    }
                } else if lookup.eligible(row) {
                    if let native = lookup.layouts.height(row.id, revision: revision, expanded: lookup.expanded(row.id)) {
                        estimate = native
                        exact = true
                    } else if lookup.layouts.environment != nil, !lookup.layouts.has(row.id, revision: revision, expanded: lookup.expanded(row.id)),
                              !streamsOffScreen(row) {
                        missing.append(row.id)
                    }
                }
                turnIDs.append(row.id)
                turnItems.append(.init(id: row.id, revision: revision, gap: row.gap, estimate: estimate, exact: exact,
                                       fold: fold))
                turnRows.append(row)
            }
            if holdable.contains(turn.turnID) {
                let unlaid = turnIDs.filter { id in
                    guard let row = rows[id], lookup.eligible(row) else { return false }
                    return !lookup.layouts.has(id, revision: revisions[id] ?? 0, expanded: lookup.expanded(id))
                }
                if !unlaid.isEmpty {
                    heldRows += turnIDs
                    heldMissing += unlaid
                    continue
                }
            }
            // A turn not in the list yet whose edited-files card is still being worked out waits
            // for it, as it waits for its heights: put in without it, the card went in after and
            // moved the rows under it (150 pt under a reader where a seek's page landed).
            if steady != nil, turn.waitsForDiff, !committedTurns.contains(turn.turnID) { turnUnready.insert(Self.diffWait) }
            shownTurns[turn.turnID] = ShownTurn(generation: turn.generation, ids: turnIDs, items: turnItems, rows: turnRows,
                                                unready: turnUnready)
            if steady != nil {
                staged.append(turn.turnID)
            } else {
                ids += turnIDs
                items += turnItems
            }
        }
        reweigh = []
        reweighTurns = []
        // Every height that landed is weighed now: no reload is owed for them (`layoutsReady`).
        wholeOwed = false
        var waitingTurns: [String] = []
        var waitingRows = 0
        var waitingAbove = 0, waitingBelow = 0
        #if DEBUG
        let lateWas = benchLate
        #endif
        if steady != nil {
            ChatPerfSignal.count("chat.buildMs", (CACurrentMediaTime() - buildStart) * 1000)
            let commitStart = CACurrentMediaTime()
            let cpuCommit = Self.cpuMs()
            if Self.countsCPU { ChatPerfSignal.count("chat.buildCpuMs", cpuCommit - cpuBuild) }
            let settled = steadyCommit(staged, streamsOffScreen: streamsOffScreen, endedTurn: endedTurn, tail: tail != nil)
            ChatPerfSignal.count("chat.commitMs", (CACurrentMediaTime() - commitStart) * 1000)
            if Self.countsCPU { ChatPerfSignal.count("chat.commitCpuMs", Self.cpuMs() - cpuCommit) }
            ids = settled.ids
            items = settled.items
            waitingTurns = Array(staged[..<settled.boundary]) + Array(staged[settled.end...])
            waitingAbove = settled.boundary
            waitingBelow = staged.count - settled.end
            for turnID in waitingTurns { waitingRows += shownTurns[turnID]?.ids.count ?? 0 }
            // A row that changed while it waits has no cell and is not in the list to reconfigure.
            if !changed.isEmpty || !forced.isEmpty {
                let present = Set(ids)
                changed = changed.filter(present.contains)
            }
            ChatPerfSignal.gauge("chat.rows", Double((tail?.prefixRows ?? 0) + ids.count))
            ChatPerfSignal.gauge("chat.rowsWaiting", Double(waitingRows))
            ChatPerfSignal.gauge("chat.turnsInMemory", Double(store.turns.count))
            ChatPerfSignal.gauge("chat.turnsOnDiskOlder", Double(store.turnsOnDisk))
            ChatPerfSignal.gauge("chat.turnsOnDiskNewer", Double(store.newerOnDisk))
        }
        layout.trailingGap = ChatTranscriptBuilder.trailingGap(after: built.last?.rows.last)
        if (tail?.prefixRows ?? 0) + ids.count + heldRows.count + waitingRows + stagedRows.count < rows.count {
            var live = Set(ids).union(heldRows)
            // The tail path's `ids` are the last turn's: the rows before it are in the list as they were.
            if let tail { live.formUnion(shownIDs[..<tail.prefixRows]) }
            for turnID in waitingTurns { live.formUnion(shownTurns[turnID]?.ids ?? []) }
            if !stagedRows.isEmpty { live.formUnion(stagedRows) }
            steady?.retain(live)
            rows = rows.filter { live.contains($0.key) }
            revisions.retain(live)
            lookup.layouts.retain(live)
            layout.retainMeasured(live)
            lookup.shownNative = lookup.shownNative.filter { live.contains($0.key) }
            lookup.shownPool = lookup.shownPool.filter { live.contains($0.key) }
            lookup.stale.formIntersection(live)
            var turnIDs = Set(turns.map(\.id))
            if !stagedTurns.isEmpty { turnIDs.formUnion(stagedTurns) }
            shownTurns = shownTurns.filter { turnIDs.contains($0.key) }
            committedTurns.formIntersection(turnIDs)
            heldOnce.formIntersection(turnIDs)
        }
        applies += 1
        lastReconfigured = changed.count
        let anchor = steady != nil || surface.following || !loaded ? nil : layout.firstRow(below: collectionView.contentOffset.y + collectionView.adjustedContentInset.top)
        // Steady: the rows at the top of what the reader sees, held where they are whatever goes in or
        // changes above them, following or not (a following chat's newest row is the controller's).
        let steadyAnchors = steady != nil && loaded ? relayoutAnchor() + steadyAnchorRows() : []
        let offsetBefore = collectionView.contentOffset.y
        let applyStart = CACurrentMediaTime()
        let cpuApply = Self.cpuMs()
        defer {
            ChatPerfSignal.count("chat.applyMs", (CACurrentMediaTime() - applyStart) * 1000)
            if Self.countsCPU { ChatPerfSignal.count("chat.applyCpuMs", Self.cpuMs() - cpuApply) }
        }
        let changesWas = layout.changes
        #if DEBUG
        // Rows on screen that take another height or another gap with this reload (the bench names them).
        var seenWas: [(id: String, height: CGFloat, top: CGFloat)] = []
        if Self.benchNamesRows, loaded {
            for path in collectionView.indexPathsForVisibleItems.sorted() {
                guard let id = dataSource.itemIdentifier(for: path), let height = layout.height(of: id), let top = layout.top(of: id) else { continue }
                seenWas.append((id, height, top))
            }
        }
        #endif
        if let tail {
            #if DEBUG
            if Self.checksReload > 0 {
                // What the whole path would set: every turn's items as weighed, in the store's order.
                var full: [ChatTranscriptLayout.Item] = []
                for turn in turns.dropLast() { full += shownTurns[turn.id]?.items ?? [] }
                if let what = layout.setTailChecked(items, from: tail.prefixRows, full: full + items) {
                    ChatPerfSignal.count("chat.reloadMismatch")
                    ChatPerfSignal.count("chat.mismatch.\(what)")
                }
            } else {
                layout.setTail(items, from: tail.prefixRows)
            }
            #else
            layout.setTail(items, from: tail.prefixRows)
            #endif
        } else {
            layout.setItems(items)
        }
        #if DEBUG
        var before: (id: String, top: CGFloat, wasTop: CGFloat)?
        for was in seenWas {
            guard let height = layout.height(of: was.id), let top = layout.top(of: was.id) else {
                ChatPerfSignal.event("chat.resized", "gone \(was.id.prefix(14)) \(rows[was.id]?.costKind ?? "?") \(Int(was.height))")
                continue
            }
            if abs(height - was.height) > 1 {
                ChatPerfSignal.event("chat.resized", "tall \(was.id.prefix(14)) \(rows[was.id]?.costKind ?? "?") \(Int(was.height))->\(Int(height))")
                // A row the reload before left at its estimate took its height while on screen.
                if lateWas.contains(was.id) {
                    ChatPerfSignal.count("chat.lateLanded")
                    ChatPerfSignal.count("chat.lateLandedPt", Double(abs(height - was.height)))
                }
            }
            if let before, abs((top - before.top) - (was.top - before.wasTop)) > 1 {
                ChatPerfSignal.event("chat.resized", "apart \(before.id.prefix(14)) \(was.id.prefix(14)) \(rows[was.id]?.costKind ?? "?") \(Int(was.top - before.wasTop))->\(Int(top - before.top))")
            }
            before = (was.id, top, was.top)
        }
        #endif
        keepRoom(turnsInList: (tail?.turnCount ?? staged.count) - waitingAbove - waitingBelow, waitingAbove: waitingAbove, waitingBelow: waitingBelow)
        keepEdgeBlocks(older: waitingAbove > 0, newer: waitingBelow > 0, anchors: steadyAnchors, offset: offsetBefore)
        // A row whose cell type changes (native and SwiftUI) is reloaded; reconfiguring one
        // must dequeue the same cell type.
        var reconfigure: [String] = []
        var reloadIDs: [String] = []
        if !forced.isEmpty {
            let present = Set(ids)
            let already = Set(changed)
            for id in forced where !already.contains(id) && present.contains(id) { changed.append(id) }
        }
        forced = []
        for id in changed {
            // A reconfigure must dequeue from the cell's own pool: a row whose pool changed (native
            // and SwiftUI, or a streaming block that became a list) is reloaded.
            if let was = lookup.shownPool[id], was != lookup.pool(for: id) { reloadIDs.append(id) } else { reconfigure.append(id) }
        }
        // The list's rows with this reload's: the tail path's `ids` are the last turn's, after the
        // first `prefixRows` of `shownIDs`.
        let firstOwn = tail?.prefixRows ?? 0
        let rowsNow = firstOwn + ids.count
        #if DEBUG
        let rowsBefore = shownIDs.count
        #if DEBUG
        // The rows this reload puts into a list that had rows, by kind (`ChatShiftRecorder`'s cause).
        var wentIn = ""
        if ChatShiftRecorder.isWanted, rowsBefore > 0, rowsNow > rowsBefore, rowsNow - rowsBefore <= 12 {
            let had = Set(shownIDs[firstOwn...])
            wentIn = " [" + ids.filter { !had.contains($0) }.map { String($0.prefix(2)) }.joined(separator: ",") + "]"
        }
        #endif
        var sprung = false
        var sprungCells = 0
        #endif
        if ChatListEngine.risesToOpenArrival, loaded, !shownIDs.isEmpty, rowsNow > shownIDs.count {
            // The tail path: every row before the turn is kept, so with none of the turn's own kept
            // the last row kept is the one before the turn.
            let had = Set(shownIDs[firstOwn...])
            var under = false
            if let firstNew = ids.firstIndex(where: { !had.contains($0) }) {
                if let lastKept = ids.lastIndex(where: had.contains) { under = firstNew > lastKept } else { under = firstOwn > 0 }
            }
            #if DEBUG
            ChatShiftRecorder.cause("arrival under=\(under) replay=\(store.lastChangeWasReplay)")
            #endif
            if under, !store.lastChangeWasReplay { turnBegan?() }
        }
        // The tail path's `ids` are the last turn's, and the rows before them are `shownIDs`' as they are.
        let idsChanged: Bool
        if let tail {
            idsChanged = shownIDs.count - tail.prefixRows != ids.count || !shownIDs[tail.prefixRows...].elementsEqual(ids)
        } else {
            idsChanged = ids != shownIDs
        }
        if idsChanged {
            var snapshot: NSDiffableDataSourceSnapshot<Int, String>
            // Only rows in both the old and the new snapshot: a reconfigure or reload of one the new
            // snapshot leaves out traps. `session-start` is the first turn's row, so when an older
            // page lands it moves into that page's first turn, which may be held until its rows are
            // laid out (`holdable`): it was shown and changed, and is not in `ids` this time.
            let both: Set<String>
            // The rows the new snapshot leaves out, among those shown (the whole path: every row it keeps).
            let gone: Set<String>
            let kept: Set<String>
            if let tail {
                // The snapshot shown with the turn's rows put in again from the first that differs:
                // the same rows in the same order as a snapshot made of every id.
                let old = Array(shownIDs[tail.prefixRows...])
                var first = 0
                while first < old.count, first < ids.count, old[first] == ids[first] { first += 1 }
                snapshot = dataSource.snapshot()
                snapshot.deleteItems(Array(old[first...]))
                snapshot.appendItems(Array(ids[first...]))
                let new = Set(ids)
                both = Set(old).intersection(new)
                gone = Set(old).subtracting(new)
                kept = []
                shownIDs.replaceSubrange((tail.prefixRows + first)..., with: ids[first...])
            } else {
                snapshot = NSDiffableDataSourceSnapshot<Int, String>()
                snapshot.appendSections([0])
                snapshot.appendItems(ids)
                both = Set(shownIDs).intersection(ids)
                gone = []
                kept = Set(ids)
                shownIDs = ids
            }
            let ofTail = tail != nil
            func keeps(_ id: String) -> Bool { ofTail ? !gone.contains(id) : kept.contains(id) }
            snapshot.reconfigureItems(reconfigure.filter { both.contains($0) })
            snapshot.reloadItems(reloadIDs.filter { both.contains($0) })
            // Rows the reader sees go away while others they see stay (a turn finished and its
            // tool calls fold into "Worked for 5s"): the rows below travel to their new places
            // on the disclosure's spring. Cut there, the page jumped under the reader (Aziz,
            // 2026-12-04). A page spilled or a jump to either end leaves nothing seen in place.
            let seen = Set(collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) })
            // Not a page arriving or leaving (the first turn's `session-start` row moves into a
            // waiting turn then), and not under a finger or a fling: those cut, with the reader's
            // row held.
            let disclosed = disclosureSprings
            let goes = disclosed || seen.contains { !keeps($0) && $0 != "session-start" }
            let free = foldSprings == 0 || disclosed
            let folds = loaded && free && !ChatStreamPace.reducesMotion
                && (disclosed || !store.lastChangeWasReplay) && !collectionView.isDragging && !collectionView.isDecelerating
                && goes && seen.contains { keeps($0) }
                && (seen.contains("session-start") ? keeps("session-start") : true)
            snapshotApplies += 1
            if folds {
                foldSprings += 1
                #if DEBUG
                sprung = true
                ChatPerfSignal.count("chat.foldSpring")
                #endif
                // A disclosure's reload runs with animations off and the rows' heights held: this one
                // change of it is drawn, its rows fading in or out where they are.
                let animationsWere = UIView.areAnimationsEnabled
                if disclosed {
                    UIView.setAnimationsEnabled(true)
                    layout.rowsSpring = true
                }
                UIView.animate(springDuration: 0.35, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                    self.dataSource.apply(snapshot, animatingDifferences: true)
                    // Carried out now, inside the spring: left to the next layout pass (the
                    // disclosure's own, which runs with animations off) the rows cut.
                    if disclosed { self.collectionView.layoutIfNeeded() }
                } completion: { [weak self] _ in
                    self?.foldSpringEnded()
                }
                if disclosed {
                    layout.rowsSpring = false
                    UIView.setAnimationsEnabled(animationsWere)
                }
                #if DEBUG
                sprungCells = collectionView.visibleCells.filter { cell in
                    cell.layer.animationKeys()?.contains { $0.hasPrefix("position") || $0.hasPrefix("bounds") } ?? false
                }.count
                #endif
            } else {
                // The reader's row is held inside the update (`ChatTranscriptLayout.updateShift`).
                for held in steadyAnchors {
                    guard let top = layout.top(of: held.id) else { continue }
                    if abs(top - held.top) > 0.5 { layout.updateShift = top - held.top }
                    break
                }
                if keepsReaderThroughPage, layout.updateShift != 0 { holdsReaderInUpdate = true }
                dataSource.apply(snapshot, animatingDifferences: false)
                layout.updateShift = 0
            }
            if Self.countsCPU {
                ChatPerfSignal.count("chat.snapshots")
                ChatPerfSignal.count("chat.snapshotCpuMs", Self.cpuMs() - cpuApply)
            }
        } else if !changed.isEmpty, reloadIDs.isEmpty, reconfigure.allSatisfy(redrawsInPlace) {
            // The same rows, only content changed (a streamed token): the cell on screen for each
            // is drawn again in place, and a row with none is drawn when it comes into view
            // (`willDisplay` draws again a cell made ahead for its old state). A snapshot apply here
            // ran UIKit's batch update over every visible cell on every token, the changed row on
            // screen or not.
            for id in reconfigure {
                lookup.stale.insert(id)
                if let cell = cell(for: id) { redraw(cell, id) }
            }
            layout.invalidateLayout()
        } else if !changed.isEmpty {
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(reconfigure)
            snapshot.reloadItems(reloadIDs)
            snapshotApplies += 1
            dataSource.apply(snapshot, animatingDifferences: false)
        } else if layout.changes != changesWas {
            layout.invalidateLayout()
        }
        // (A reload that changed nothing laid out, such as a height landing for a page that still
        // waits, invalidated the layout anyway: with rows on screen that was a pass over every cell,
        // several times a frame while pages were read toward a far place.)
        // Rows inserted or resized above a reader scrolled up do not move what they read.
        if let anchor, let top = layout.top(of: anchor.id), abs(top - anchor.top) > 0.5 {
            collectionView.contentOffset.y += top - anchor.top
        }
        for held in steadyAnchors {
            guard let top = layout.top(of: held.id) else { continue }
            if abs(top - held.top) > 0.5 {
                // What the update did not already move it by.
                let rest = top - held.top - (collectionView.contentOffset.y - offsetBefore)
                if abs(rest) > 0.5 { collectionView.contentOffset.y += rest }
                ChatPerfSignal.count("chat.heldPt", Double(abs(top - held.top)))
            }
            break
        }
        // A relayout's reader: what the update could not give (a row that fills the screen is held by
        // its depth), and the hold's end, once no row in the list is at an estimate.
        if relayoutReader != nil, heldReader == nil {
            holdReaderPlace()
            relayoutOffset = collectionView.contentOffset.y
            #if DEBUG
            relayoutReloads += 1
            #endif
            if lateOut == 0 { endRelayoutHold("measured") }
        }
        holdsReaderInUpdate = false
        #if DEBUG
        noteEdgeBlockChange()
        let anchorShift = anchor.flatMap { held in layout.top(of: held.id).map { $0 - held.top } } ?? 0
        ChatMotionLog.note(String(format: "agent reload rows=%d changed=%d anchor=%.1f height=%.1f inh=%.3f", (tail?.prefixRows ?? 0) + ids.count, changed.count,
                                  anchorShift, layout.contentHeight, UIView.inheritedAnimationDuration))
        // What this reload did to the reader's rows, for a shift seen in its frame (`ChatShiftRecorder`).
        let heldBy = steadyAnchors.lazy.compactMap { held in self.layout.top(of: held.id).map { $0 - held.top } }.first ?? anchorShift
        ChatShiftRecorder.cause(String(format: "reload %+d c%d held%.0f", rowsNow - rowsBefore, changed.count, Double(heldBy)) + wentIn + (sprung ? " spring a\(sprungCells)" : ""))
        #endif
        // The next reload may be of the last turn alone: every turn is in the list (none waits, none
        // is held, no frame row), and no turn before the last has a row without its height.
        // A reload that left rows to be measured later (the stream's end with `chat.streamEnd` at ahead,
        // a spent budget) is followed by a whole one: those rows land in reloads of their own.
        if tails, steady != nil, lateRows == 0, waitingAbove == 0, waitingBelow == 0, heldRows.isEmpty, let lastID = staged.last, lastID == turns.last?.id,
           let lastShown = shownTurns[lastID],
           tail != nil || (staged.count == turns.count && !staged.dropLast().contains { !(shownTurns[$0]?.unready.isEmpty ?? true) }) {
            let total = (tail?.prefixRows ?? 0) + ids.count
            tailBase = TailBase(turnCount: turns.count, lastTurn: lastID, prefixRows: total - lastShown.ids.count,
                                columnWidth: layout.columnWidth, shownTurnCount: shownTurns.count, committedCount: committedTurns.count)
        }
        loaded = true
        warmHostedOnce()
        readFirstPageAheadOnce()
        if seekLands, !ids.isEmpty, !store.isSeeking {
            seekLands = false
            landPlace()
        }
        if let landed = topJump, !ids.isEmpty {
            topJump = nil
            landed()
        }
        if !heldMissing.isEmpty { prepare(heldMissing, urgent: true) }
        if !missing.isEmpty { prepare(missing, urgent: false) }
        queueWarmUp(weighed)
        spillIfResting()
        // A reader on their way to a far place (over the room, or held at the rows' end while page
        // after page goes in): the pages behind them go to disk.
        if length != nil || wantedPlace != nil, store.turns.count > 2 * AgentChatStore.windowTrigger { spillAroundReader(factor: 2) }
        if wantedPlace != nil { Task { @MainActor [weak self] in self?.placeApplied() } }
        reloaded?()
        placeEdgeSpinners()
        // After the layout pass that places what this reload put in.
        if (source.pagesHistory && store.hasEarlierHistory && !store.isLoadingEarlier) || source.earlier?.canLoad() == true
            || (endsBeforeNewest && !store.isLoadingNewer) {
            Task { @MainActor [weak self] in self?.readAheadIfNear() }
        }
    }

    /// A subagent frame row's generation: the same while its content is (negative, so never one
    /// of the builder's counter values).
    private static func frameGeneration(_ row: ChatRow) -> Int {
        var hasher = Hasher()
        hasher.combine(String(reflecting: row.kind))
        return -abs(hasher.finalize() % 1_000_000_000) - 1
    }

    /// Applies a disclosure change the list has not reloaded for yet (its observation reloads on
    /// a later turn of the main queue): a held disclosure's line lets go only once its row shows
    /// the change (`ChatTranscriptController.endFoldHold`).
    func reloadIfDisclosuresChanged() {
        guard disclosuresPending else { return }
        reload()
    }

    /// A disclosure changed since the last reload.
    var disclosuresPending: Bool { surface.disclosures.revision != shownDisclosures }

    /// `TranscriptFoldHold.swap`: a tapped disclosure's row shows its SwiftUI view now, in the state
    /// it drew (a native row at rest is swapped for the same row in SwiftUI), with no animation.
    func showSettlingRows() {
        UIView.performWithoutAnimation {
            reloadIfDisclosuresChanged()
            collectionView.layoutIfNeeded()
        }
    }

    /// `TranscriptFoldHold.resize`, right after the disclosure changed inside its SwiftUI animation:
    /// the rows on screen move to their new heights on a UIKit spring of the same curve
    /// (`cmuxMobileSmooth`). The opening row grows (clipped to its bounds, so its body shows from its
    /// top edge down) and the rows below move with its edge.
    ///
    /// The list's reload (which reconfigures the changed row and every native row on screen) runs
    /// first, with no animation and with the rows' heights held (`ChatTranscriptLayout.holdsHeights`),
    /// so it changes what the cells draw but not where. Each row's new height is then measured from
    /// its cell and given to the layout, and the spring lays the rows out at them. Left to the
    /// observation's reload and the cells' self-sizing, both landed while the spring ran: the rows
    /// below cross-faded between two places, and a body whose height resolves in a later SwiftUI pass
    /// (a tool's code card) drew at full height over the rows below at once.
    func resizeForFold() {
        foldSprings += 1
        layout.holdsHeights = true
        let springsWere = foldSprings
        disclosureSprings = Self.springsDisclosedRows
        if disclosureSprings { layout.keepRowsForSpring() }
        UIView.performWithoutAnimation {
            reloadIfDisclosuresChanged()
            collectionView.layoutIfNeeded()
        }
        if disclosureSprings { layout.forgetRowsForSpring() }
        disclosureSprings = false
        // The reload put rows in or took rows out on the spring (`chat.discloseRows`).
        let rowsSprang = foldSprings > springsWere
        let cells = collectionView.visibleCells
        // Where the rows around the screen are before the spring (two screens each way).
        let around = collectionView.bounds.insetBy(dx: 0, dy: -2 * collectionView.bounds.height)
        layout.springFrom = Dictionary((layout.layoutAttributesForElements(in: around) ?? []).compactMap { attributes in
            dataSource.itemIdentifier(for: attributes.indexPath).map { ($0, attributes.frame.minY) }
        }, uniquingKeysWith: { first, _ in first })
        var resized = false
        for case let cell as ChatRowCell in cells {
            guard let id = rowID(of: cell) else { continue }
            // The height its cell measured for this state before (a second open or close): the
            // spring ends where the cell's own sizing will put it. A fresh fit can come up short
            // while the body has not resolved yet, and the row would snap when the hold ends.
            if let known = layout.knownHeight(of: id), abs(known.width - cell.bounds.width) < 0.5 {
                if layout.layOut(id, at: known.height) { resized = true }
                continue
            }
            cell.contentView.setNeedsLayout()
            cell.contentView.layoutIfNeeded()
            let size = cell.contentView.systemLayoutSizeFitting(
                CGSize(width: cell.bounds.width, height: UIView.layoutFittingCompressedSize.height),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
            if layout.layOut(id, at: max(1, ceil(size.height))) { resized = true }
        }
        // Nothing else to move: the rows' own spring ends the hold on the heights.
        if rowsSprang, !resized { return foldSpringEnded() }
        let clipped = resized ? cells.filter { !$0.clipsToBounds } : []
        for cell in clipped { cell.clipsToBounds = true }
        if resized { layout.invalidateLayout() }
        // A batch update, not a layout pass: a row pushed below the visible rect gets no attributes in a
        // layout pass, so its cell stayed where it was drawn and faded out there (a second copy of the
        // rows under an opening body); a batch update moves every shown cell to its new place.
        UIView.animate(springDuration: 0.35, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.collectionView.performBatchUpdates(nil)
        } completion: { [weak self] _ in
            for cell in clipped { cell.clipsToBounds = false }
            guard let self else { return }
            self.foldSpringEnded()
        }
    }

    /// A spring over the rows ended (a tapped disclosure's, or a finished turn's fold): with none
    /// left running, the layout lets go of the heights it held.
    private func foldSpringEnded() {
        foldSprings -= 1
        guard foldSprings == 0 else { return }
        layout.springFrom = [:]
        layout.holdsHeights = false
        // A row that grew while its height was held (a running tool's output coming in
        // under the spring) drew over the rows below, and nothing sized it again until its
        // content next changed: every row on screen measures itself now.
        for case let cell as ChatRowCell in collectionView.visibleCells {
            cell.known = nil
            cell.contentView.invalidateIntrinsicContentSize()
        }
    }

    /// Disclosure springs running (`resizeForFold`); the layout holds its heights while any does.
    private var foldSprings = 0

    private func rowID(of cell: UICollectionViewCell) -> String? {
        collectionView.indexPath(for: cell).flatMap { dataSource.itemIdentifier(for: $0) }
    }

    /// Whether a measurement of `item`'s row is of the state its item records
    /// (`ChatTranscriptLayout.measuresSettle`): with no disclosure change pending, or one that
    /// leaves this row's disclosures (`ChatRowLookup.fold`) as its item has them.
    private func measureSettles(_ item: ChatTranscriptLayout.Item) -> Bool {
        guard disclosuresPending, let row = rows[item.id] else { return true }
        return lookup.fold(row) == item.fold
    }

    // MARK: Steady

    /// A row measured as a SwiftUI row: not a native kind in the state it is in, or a native kind
    /// whose layout came back as "draw it in SwiftUI" (inline math).
    private func steadyHosted(_ row: ChatRow, revision: Int) -> Bool {
        guard lookup.eligible(row) else { return true }
        let open = lookup.expanded(row.id)
        return lookup.layouts.has(row.id, revision: revision, expanded: open)
            && lookup.layouts.height(row.id, revision: revision, expanded: open) == nil
    }

    /// The SwiftUI row `id` as it is now, if it still waits for its height (`ChatSteadyHeights.pending`).
    private func steadyPending(_ id: String) -> (row: ChatRow, state: ChatSteadyHeights.State)? {
        guard let steady, let row = rows[id] else { return nil }
        let state = ChatSteadyHeights.State(revision: revisions[id] ?? 0, fold: lookup.fold(row), hosted: true)
        guard steady.height(id, state) == nil, steadyHosted(row, revision: state.revision) else { return nil }
        return (row, state)
    }

    /// The first rows under the top of what the reader sees, with their tops. Never the session
    /// line: it is the first turn's row, so when an older page goes in it moves to that page's top.
    private func steadyAnchorRows() -> [(id: String, top: CGFloat)] {
        var out: [(id: String, top: CGFloat)] = []
        var y = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        for _ in 0..<6 {
            guard let row = layout.firstRow(below: y) else { break }
            if row.id != "session-start" {
                out.append(row)
                if out.count == 3 { break }
            }
            y = row.top + (layout.height(of: row.id) ?? 0) + 0.5
        }
        return out
    }

    /// Which of the weighed turns are in the list, and what the rest wait for.
    ///
    /// The list holds the newest turns, down from `boundary`. A turn that was in the list stays in
    /// it. A turn above goes in only once every row of it has its exact height, so nothing that goes
    /// in is resized after: on open the newest two screens go in at once and the rest follow from
    /// the bottom up as their heights land; an older page goes in whole.
    ///
    /// Rows in the list that have no exact height (new or changed) get it here, on the main thread,
    /// newest first and within a bound (`steadySyncRows`, `steadySyncSeconds`); past the bound a row
    /// shows at its estimate and is measured with the waiting ones.
    ///
    /// `tail` (`reloadsTail`): `staged` is the chat's last turn alone, every turn before it is in the
    /// list with its heights, and the turns in the list stay the ones they are.
    private func steadyCommit(_ staged: [String], streamsOffScreen: (ChatRow) -> Bool, endedTurn: String? = nil, tail: Bool = false)
        -> (ids: [String], items: [ChatTranscriptLayout.Item], boundary: Int, end: Int) {
        guard let steady else { return ([], [], staged.count, staged.count) }
        let openMark = ChatOpenTrace.mark()
        defer { ChatOpenTrace.end("list.commit", openMark) }
        let screen = collectionView.bounds.height > 0 ? collectionView.bounds.height : 900
        let firstCommitted = staged.firstIndex { committedTurns.contains($0) }
        let opens = firstCommitted == nil
        // Turns after the last one in the list (a page of newer turns back from disk, the newest
        // turns once none is left there) go in once their heights are known, as older ones do
        // above: the reader is on their way to them. The chat's own newest turn is live and goes
        // in at once, as does everything for a reader following the newest row.
        var end = staged.count
        if let lastCommitted = staged.lastIndex(where: { committedTurns.contains($0) }), !surface.following {
            end = lastCommitted + 1
            while end < staged.count {
                if let turn = shownTurns[staged[end]] {
                    let live = end == staged.count - 1 && !endsBeforeNewest
                    guard turn.unready.isEmpty || steadyForcesWaiting || live else { break }
                }
                end += 1
            }
        }
        var boundary = end
        // A seek's page (`seekIfOverRoom`) opens the same way: the reader is at its first turns.
        let fromTop = topJump != nil || seekLands
        if opens, fromTop {
            // Jump to top: the list opens on the chat's first turns. They go in at once (two
            // screens of them); the turns after wait for their heights, as a page below does.
            boundary = 0
            end = 0
            var rowsIn = 0
            var heightIn: CGFloat = 0
            while end < staged.count {
                if let turn = shownTurns[staged[end]] {
                    let primes = rowsIn < Self.steadyPrimeRows || heightIn < screen * 2
                    guard primes || turn.unready.isEmpty || steadyForcesWaiting else { break }
                    rowsIn += turn.ids.count
                    heightIn += turn.items.reduce(0) { $0 + $1.estimate + $1.gap }
                }
                end += 1
            }
        }
        var rowsIn = 0
        var heightIn: CGFloat = 0
        for index in (0..<end).reversed() where !(opens && fromTop) {
            guard let turn = shownTurns[staged[index]] else { continue }
            let shownBefore = firstCommitted.map { index >= $0 } ?? false
            if !shownBefore {
                let primes = opens && (rowsIn < Self.steadyPrimeRows || heightIn < screen * 2)
                guard primes || turn.unready.isEmpty || steadyForcesWaiting else { break }
            }
            boundary = index
            if opens {
                rowsIn += turn.ids.count
                heightIn += turn.items.reduce(0) { $0 + $1.estimate + $1.gap }
            }
        }
        streamUnmeasured = nil
        // Exact heights for the rows in the list that lack one.
        let start = CACurrentMediaTime()
        let cellWidth = layout.columnWidth
        var budget = Self.steadySyncRows
        var late: [String] = []
        // Row `position` of `turn` gets its exact height now, on the main thread.
        func measureNow(_ turn: inout ShownTurn, _ position: Int, _ row: ChatRow, in turnID: String) {
            let id = turn.ids[position]
            var item = turn.items[position]
            if lookup.eligible(row), let native = lookup.layouts.makeNow(row, revision: item.revision, expanded: lookup.expanded(id)) {
                item.estimate = native.height
                item.exact = true
                steady.note(id, ChatSteadyHeights.State(revision: item.revision, fold: item.fold, hosted: false), height: native.height)
            } else {
                let height = steady.measure(row, context: lookup.context, width: cellWidth)
                steady.note(id, ChatSteadyHeights.State(revision: item.revision, fold: item.fold, hosted: true), height: height)
                layout.seed(id, revision: item.revision, fold: item.fold, height: height, width: cellWidth)
                if landsWhole { keepHeight(row, fold: item.fold, height: height) }
                item.estimate = height
                item.exact = false
            }
            turn.items[position] = item
            turn.unready.remove(id)
            ChatPerfSignal.count("chat.measuredNow")
            ChatPerfSignal.count(committedTurns.contains(turnID) ? "chat.measuredNowOld" : "chat.measuredNowNew")
        }
        // The native ones among them are laid out on every core at once first; the loops below then
        // find each made.
        var together: [ChatNativeLayouts.Job] = []
        var gathered: Set<String> = []
        // `chat.lateRows` at `near`: the rows the reader is about to see get their heights first,
        // whatever the bound, and the bound applies to the rest. Left at their estimates, each
        // changed height on screen when its own landed (the phones: rows of the chat's first turns
        // after a jump to the top, and every row on screen after a change of text size far from
        // the newest rows).
        let near = cellWidth > 0 && (Self.measuresNear || relayoutReader != nil)
            && (boundary..<end).contains { shownTurns[staged[$0]].map { !$0.unready.isEmpty } ?? false }
        var flat: [(turn: Int, position: Int, id: String)] = []
        // Where the reader will be: on the newest rows (a chat that opens or follows), on the
        // chat's first rows (a jump to the top, a seek's page), or where their first row is held.
        var nearFrom = 0
        var reachUp: CGFloat = 0, reachDown: CGFloat = 0
        // The rows from there down and up, as far as the heights `height` gives them reach.
        func around(_ height: (Int) -> CGFloat) {
            var used: CGFloat = 0
            var at = nearFrom
            while at < flat.count, used < reachDown {
                used += height(at)
                at += 1
            }
            used = 0
            at = nearFrom - 1
            while at >= 0, used < reachUp {
                used += height(at)
                at -= 1
            }
        }
        if near {
            for index in boundary..<end {
                guard let turn = shownTurns[staged[index]] else { continue }
                for position in turn.ids.indices { flat.append((index, position, turn.ids[position])) }
            }
            nearFrom = flat.count
            (reachUp, reachDown) = (2 * screen, 0)
            if opens, fromTop {
                nearFrom = 0
                (reachUp, reachDown) = (0, 2 * screen)
            } else if !opens, !surface.following {
                let inset = collectionView.adjustedContentInset.top
                let reader = (heldReader ?? relayoutReader.map { (id: $0.id, y: $0.y) }).map { (id: $0.id, y: $0.y - inset) }
                    ?? steadyAnchorRows().first.map { (id: $0.id, y: $0.top - collectionView.contentOffset.y - inset) }
                if let reader, let at = flat.firstIndex(where: { $0.id == reader.id }) {
                    let y = max(0, reader.y)
                    nearFrom = at
                    (reachUp, reachDown) = (screen + y, 2 * screen - y)
                }
            }
            // By their estimates first: these are the layouts to make.
            around { at in
                let entry = flat[at]
                guard let turn = shownTurns[staged[entry.turn]] else { return 0 }
                if turn.unready.contains(entry.id), together.count < Self.steadySyncRows, let row = rows[entry.id], !streamsOffScreen(row),
                   let job = lookup.job(for: entry.id) {
                    together.append(job)
                    gathered.insert(entry.id)
                }
                return turn.items[entry.position].estimate + turn.items[entry.position].gap
            }
        }
        gather: for turnIndex in (boundary..<end).reversed() {
            guard let turn = shownTurns[staged[turnIndex]], !turn.unready.isEmpty else { continue }
            for id in turn.ids.reversed() where turn.unready.contains(id) && !gathered.contains(id) {
                guard together.count < Self.steadySyncRows else { break gather }
                guard let row = rows[id], !streamsOffScreen(row), let job = lookup.job(for: id) else { continue }
                together.append(job)
            }
        }
        if cellWidth > 0 { lookup.layouts.makeTogether(together) }
        if near {
            let nearStart = CACurrentMediaTime()
            var measured = 0
            // Then by their exact heights, each as it is measured.
            around { at in
                let entry = flat[at], turnID = staged[entry.turn]
                guard var turn = shownTurns[turnID] else { return 0 }
                if turn.unready.contains(entry.id), let row = rows[entry.id], !streamsOffScreen(row) {
                    measureNow(&turn, entry.position, row, in: turnID)
                    shownTurns[turnID] = turn
                    measured += 1
                }
                return turn.items[entry.position].estimate + turn.items[entry.position].gap
            }
            budget -= measured
            if measured > 0 {
                ChatPerfSignal.count("chat.nearRows", Double(measured))
                ChatPerfSignal.count("chat.nearMs", (CACurrentMediaTime() - nearStart) * 1000)
            }
        }
        var index = end - 1
        while index >= boundary {
            let turnID = staged[index]
            index -= 1
            guard var turn = shownTurns[turnID], !turn.unready.isEmpty else { continue }
            for position in turn.ids.indices.reversed() {
                let id = turn.ids[position]
                guard turn.unready.contains(id), let row = rows[id] else { continue }
                // A streaming row the reader scrolled away from is laid out when it comes into view.
                if streamsOffScreen(row) {
                    // The answer still runs: laid out when the reader nears it. It ended
                    // (`endedTurn`): laid out ahead with the late rows, off the main thread.
                    if row.turnID == endedTurn {
                        late.append(id)
                        ChatPerfSignal.count("chat.endAhead")
                    } else {
                        streamUnmeasured = id
                    }
                    continue
                }
                guard budget > 0, CACurrentMediaTime() - start < Self.steadySyncSeconds, cellWidth > 0 else {
                    late.append(id)
                    continue
                }
                budget -= 1
                measureNow(&turn, position, row, in: turnID)
            }
            shownTurns[turnID] = turn
        }
        // A tail reload looks at the last turn alone: what the rest of the list still waits for stands.
        if !tail { lateOut = late.count }
        #if DEBUG
        benchLate = Set(late)
        #endif
        if !late.isEmpty { ChatPerfSignal.count("chat.lateRows", Double(late.count)) }
        lateRows = late.count
        if opens { ChatPerfSignal.count("chat.opens") }
        // The rest are measured ahead, nearest the list first: native rows off the main thread,
        // SwiftUI rows a few milliseconds a frame.
        var hosted: [String] = []
        var jobs: [ChatNativeLayouts.Job] = []
        // `whole`: rows of waiting turns that have their height and were not weighed since it landed.
        var unweighed: [String] = []
        func queue(_ id: String) {
            guard let row = rows[id] else { return }
            let revision = revisions[id] ?? 0
            if steadyHosted(row, revision: revision) {
                hosted.append(id)
                if landsWhole, steady.height(id, ChatSteadyHeights.State(revision: revision, fold: lookup.fold(row), hosted: true)) != nil,
                   weighedAgain[id] != revision {
                    unweighed.append(id)
                }
            } else if let job = lookup.job(for: id) {
                jobs.append(job)
            } else if landsWhole, lookup.layouts.height(id, revision: revision, expanded: lookup.expanded(id)) != nil, weighedAgain[id] != revision {
                unweighed.append(id)
            }
        }
        for id in late { queue(id) }
        var ahead = 0
        var below = end
        while below < staged.count, ahead < Self.steadyAhead {
            if let turn = shownTurns[staged[below]] {
                for id in turn.ids where turn.unready.contains(id) {
                    ahead += 1
                    queue(id)
                }
            }
            below += 1
        }
        var above = boundary - 1
        while above >= 0, ahead < Self.steadyAhead {
            if let turn = shownTurns[staged[above]] {
                for id in turn.ids.reversed() where turn.unready.contains(id) {
                    ahead += 1
                    queue(id)
                }
            }
            above -= 1
        }
        steady.setQueue(hosted)
        if !unweighed.isEmpty {
            // Their heights landed with no reload after (a turn's rows all laid out, the turn still
            // marked as waiting for them: it waited `steadyWaitSeconds` twice, 5 s, and was forced
            // in; every bench run's chat opened with one). Weighed again now, once per revision.
            if weighedAgain.count > 4000 { weighedAgain = [:] }
            for id in unweighed {
                weighedAgain[id] = revisions[id] ?? 0
                reweigh.insert(id)
                if let row = rows[id] { reweighTurns.insert(row.turnID) }
            }
            ChatPerfSignal.count("chat.landWeighedAgain", Double(unweighed.count))
            if !layoutsLanding {
                layoutsLanding = true
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.layoutsLanding = false
                    #if DEBUG
                    self.reloadCause = "again"
                    #endif
                    self.reload()
                }
            }
        }
        var from = 0
        while from < jobs.count {
            let to = min(jobs.count, from + 40)
            if landsWhole {
                let started = lookup.layouts.prepare(Array(jobs[from..<to]), urgent: true, always: true) { [weak self] ready in
                    self?.wholeBatchReady(ready)
                }
                if started { wholeBatches += 1 }
            } else {
                lookup.layouts.prepare(Array(jobs[from..<to]), urgent: true) { [weak self] ready in self?.layoutsReady(ready) }
            }
            from = to
        }
        var ids: [String] = []
        var items: [ChatTranscriptLayout.Item] = []
        if landsWhole {
            // Room for every row at once: grown as the turns were appended, the two arrays were
            // copied again and again, a few thousand rows each time (29 to 32 ms of a reload in a
            // 300-turn chat, by the stall sampler's stacks).
            ids.reserveCapacity(shownIDs.count + 256)
            items.reserveCapacity(shownIDs.count + 256)
        }
        for index in boundary..<end {
            guard let turn = shownTurns[staged[index]] else { continue }
            ids += turn.ids
            items += turn.items
        }
        if !tail {
        #if DEBUG
            // Turns of a page (older or newer) that go into a list already showing others.
            if firstCommitted != nil, store.lastChangeWasReplay || steadyWaitingTurns + steadyWaitingBelow > 0 {
                landEntered = staged[boundary..<end].reduce(0) { $0 + (committedTurns.contains($1) ? 0 : 1) }
            }
        #endif
            committedTurns = Set(staged[boundary..<end])
        }
        steadyWaitingTurns = boundary
        steadyWaitingBelow = staged.count - end
        steadyForcesWaiting = false
        let waiting = boundary + staged.count - end
        if waiting == 0 {
            steadyWaitCheck?.cancel()
            steadyWaitCheck = nil
        } else if steadyWaitCheck == nil {
            let waitingAt = waiting
            steadyWaitCheck = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(Self.steadyWaitSeconds))
                guard !Task.isCancelled, let self else { return }
                self.steadyWaitCheck = nil
                let waitingNow = self.steadyWaitingTurns + self.steadyWaitingBelow
                guard waitingNow > 0 else { return }
                // Nothing went in for the whole wait: put the waiting turns in as they are.
                if waitingNow >= waitingAt {
                    self.steadyForcesWaiting = true
                    ChatPerfSignal.count("chat.forcedIn")
                }
                #if DEBUG
                self.reloadCause = "wait"
                self.noteWaitingRows()
                #endif
                self.reload()
            }
        }
        return (ids, items, boundary, end)
    }

    /// Native layouts (attributed text and frames) are kept for the rows around the reader. A row
    /// farther away keeps its height only (`ChatSteadyHeights`), and is laid out again off the main
    /// thread as the reader nears it (`steadyWarmNear`, and the list's prefetch).
    private func steadyTrimLayouts(window: Int, always: Bool = false) {
        guard steady != nil, always || shownIDs.count > window * 3 else { return }
        let visible = collectionView.indexPathsForVisibleItems.map(\.item)
        guard let low = visible.min(), let high = visible.max(), low < shownIDs.count else { return }
        let from = max(0, low - window), to = min(shownIDs.count, high + window + 1)
        guard from > 0 || to < shownIDs.count else { return }
        var keep = Set(shownIDs[from..<to])
        // Rows not in the list yet keep theirs: they are about to go in.
        for (turnID, turn) in shownTurns where !committedTurns.contains(turnID) { keep.formUnion(turn.ids) }
        if !stagedRows.isEmpty { keep.formUnion(stagedRows) }
        lookup.layouts.retain(keep)
    }

    /// As the reader moves through a long transcript, the rows ahead get their native layouts back
    /// off the main thread before their cells are asked for.
    private func steadyWarmNear() {
        guard steady != nil, shownIDs.count > 200 else { return }
        guard let first = collectionView.indexPathsForVisibleItems.first?.item, abs(first - steadyWarmedAt) >= 24 else { return }
        steadyWarmedAt = first
        spillAroundReader(factor: 2)
        guard shownIDs.count > Self.steadyLayoutWindow * 3 else { return }
        let from = max(0, min(shownIDs.count, first - 120)), to = min(shownIDs.count, first + 160)
        guard from < to else { return }
        prepare(Array(shownIDs[from..<to]), urgent: false)
    }

    // MARK: A page made ready before it goes in (`devswitch.chat.landing = whole`)

    /// What the first SwiftUI row measured off screen pays for is paid while the chat rests: the web
    /// markdown renderer (its first use loads WebKit) and the row view's first build (Swift's
    /// metadata for its types). Left to the first page with such a row, an answer with math, they
    /// took 35 to 56 ms of the main thread in one frame of a fling (the scroll bench, by its stacks).
    private func warmHostedSizing() {
        Task { @MainActor [weak self] in
            // After the chat's own opening (its push, its first rows), and never while the list moves.
            try? await Task.sleep(for: .milliseconds(1500))
            // Two slices a frame apart, each with the list still: neither can be cut shorter.
            for slice in 0..<2 {
                var tries = 0
                while self?.restsNow == false, tries < 150 {
                    tries += 1
                    try? await Task.sleep(for: .milliseconds(200))
                }
                guard let self, self.restsNow, let steady = self.steady else { return }
                let start = ChatPerfSignal.cpuMs()
                if slice == 0 {
                    _ = WebMarkdownRenderer.shared.lastWidth
                } else {
                    let sample = ChatRow(id: "warm-sizer#0", turnID: "warm-sizer",
                                         kind: .block(messageID: "warm-sizer", block: MarkdownBlock(id: 0, kind: .paragraph("$x^2$"))), gap: 0)
                    _ = steady.measure(sample, context: self.lookup.context, width: self.layout.columnWidth)
                }
                ChatPerfSignal.count("chat.hostedWarmMs", ChatPerfSignal.cpuMs() - start)
                await DisplayFrame.next()
            }
        }
    }

    /// The list has its first rows and a width, and nothing moves it.
    private var restsNow: Bool { loaded && layout.columnWidth > 0 && !isMoving }

    /// What a SwiftUI row shows, as a number: the same for the same content in this run of the app.
    private static func contentMark(of row: ChatRow) -> Int {
        var hasher = Hasher()
        hasher.combine(String(reflecting: row.kind))
        return hasher.finalize()
    }

    /// Keeps a SwiftUI row's measured height for when its page comes back from disk.
    ///
    /// Not a row that is SwiftUI because its text needs the web renderer (math): its height is the
    /// renderer's, measured in a web view some time after the row is first sized, so the height
    /// measured here can be the stand-in's. Such a row is measured again each time, as before
    /// (kept, it came back from disk 27 pt short and grew under the reader: the scroll bench).
    private func keepHeight(_ row: ChatRow, fold: Int, height: CGFloat) {
        guard !lookup.eligible(row) else { return }
        if keptHosted.count > 4000 { keptHosted = [:] }
        keptHosted[row.id] = KeptHeight(mark: Self.contentMark(of: row), fold: fold, width: layout.columnWidth, height: height)
    }

    /// The height `row` was measured at, if it shows now what it showed then.
    private func keptHeight(_ row: ChatRow, fold: Int) -> CGFloat? {
        guard let kept = keptHosted[row.id], kept.fold == fold, abs(kept.width - layout.columnWidth) < 0.5,
              kept.mark == Self.contentMark(of: row) else { return nil }
        ChatPerfSignal.count("chat.landKept")
        #if DEBUG
        landing?.kept += 1
        #endif
        return kept.height
    }

    /// A page of older turns is about to go in front of the turns shown (`AgentChatStore.stager`):
    /// what the reloads after its arrival would do for its rows is done here first, a slice of main
    /// thread work a frame, and the turns go into the chat when this returns. The one reload that
    /// follows finds every turn built and weighed and every row's height known, and puts the page
    /// in with one change to the list.
    ///
    /// Anything that stops this early (the text size changed, a new chat, the time allowed ran out)
    /// leaves the page to go in the way it does with the switch off.
    func stageEarlier(_ older: [AgentTurn], hasEarlierAfter: Bool) async {
        guard !older.isEmpty else { return }
        await stage(older + source.turns(), range: 0..<older.count, hasEarlier: hasEarlierAfter, endsEarly: store.newerOnDisk > 0)
    }

    /// The same for a page of newer turns coming back from disk after the turns shown.
    func stageNewer(_ turns: [AgentTurn], from: Int, endsEarly: Bool) async {
        guard from < turns.count else { return }
        await stage(turns, range: from..<turns.count, hasEarlier: store.hasEarlierHistory, endsEarly: endsEarly)
    }

    private func stage(_ turns: [AgentTurn], range: Range<Int>, hasEarlier: Bool, endsEarly: Bool) async {
        // The page before this one went into the chat and its reload is on its way: after it.
        if landsWhole, !stagedTurns.isEmpty { await DisplayFrame.next() }
        guard landsWhole, steady != nil, loaded, !surface.holdsTranscript, lookup.layouts.environment != nil, layout.columnWidth > 0,
              !shownIDs.isEmpty, stageLayouts.isEmpty, stagedTurns.isEmpty else { return }
        if await stagePage(turns, range: range, hasEarlier: hasEarlier, endsEarly: endsEarly) {
            ChatPerfSignal.count("chat.landStaged")
            stageLayouts = []
            return
        }
        ChatPerfSignal.count("chat.landStageStopped")
        reloadWhenStageLayoutsLand()
    }

    /// A stage stopped and its page goes in as it is: the layouts still on their way ask for the
    /// reload that takes their rows in (no batch of the list's own will: the rows are already queued).
    private func reloadWhenStageLayoutsLand() {
        let tasks = stageLayouts
        let ids = Array(stagedRows)
        stageLayouts = []
        guard !tasks.isEmpty else { return }
        Task { @MainActor [weak self] in
            for task in tasks { await task.value }
            self?.layoutsReady(ids)
        }
    }

    /// The reader jumped to an end of the chat: the page being made ready goes in now, as it is
    /// (the store puts it in right after this), and the reload that follows takes its rows as the chat's own.
    func stopStaging() {
        guard !stagedTurns.isEmpty else { return }
        stageEpoch &+= 1
        reloadWhenStageLayoutsLand()
        stagedUntil = 0
    }

    /// `stage`'s work; false when it stopped before the page was ready.
    ///
    /// In order: the rows are built a few turns a frame (`ChatTranscriptBuilder.buildAhead`), each
    /// slice's native rows going to be laid out off the main thread at once; the SwiftUI rows among
    /// them take a kept height or are measured, within each frame's share; each turn is weighed as
    /// `reload` weighs it; and the frame after that is left to the reload that puts the page in.
    private func stagePage(_ turns: [AgentTurn], range: Range<Int>, hasEarlier: Bool, endsEarly: Bool) async -> Bool {
        guard let steady, let environment = lookup.layouts.environment else { return false }
        stageEpoch &+= 1
        let epoch = stageEpoch
        let deadline = CACurrentMediaTime() + Self.stageSeconds
        stagedTurns = Set(turns[range].map(\.id))
        stagedRows = []
        stagedUntil = deadline + 2
        builder.ahead = stagedTurns
        let disclosures = surface.disclosures
        // `reload`'s arguments to the builder, as they will be when the page is in.
        let earlierHistory = source.pagesHistory && hasEarlier
        let startLabels = store.startLabels
        let permission = endsEarly ? nil : store.pendingPermission
        let askOpen = !endsEarly && (store.pendingPermission != nil || store.pendingQuestion != nil)
        let barHidden = surface.permissionBarHidden
        func holds() -> Bool {
            epoch == stageEpoch && lookup.layouts.environment == environment && CACurrentMediaTime() < deadline
        }
        func share() -> Double { isMoving ? Self.stageScrollBudget : Self.stageRestBudget }
        // One slice of work a frame: `began` and `cpuStart` are the slice going on.
        var began = CACurrentMediaTime()
        var cpuStart = ChatPerfSignal.cpuMs()
        func spent() -> Bool { CACurrentMediaTime() - began >= share() }
        func nextFrame() async -> Bool {
            landSlice(cpuStart)
            await DisplayFrame.next()
            began = CACurrentMediaTime()
            cpuStart = ChatPerfSignal.cpuMs()
            return holds()
        }

        // The rows, a few turns a frame.
        var page: [ChatTurnRows] = []
        // Takes `built` as the page's turns from `start` on: their rows get a revision and the native
        // ones go to be laid out. False: a row's id is another turn's (the session line moving
        // turns, a repeated id), which the reload sorts out as it does with the switch off.
        func take(_ built: [ChatTurnRows], at start: Int) -> Bool {
            var jobs: [ChatNativeLayouts.Job] = []
            for (offset, turn) in built.enumerated() {
                let index = start - range.lowerBound + offset
                if index < page.count {
                    if page[index].generation == turn.generation { continue }
                    page[index] = turn
                } else {
                    page.append(turn)
                }
                for row in turn.rows {
                    if let known = rows[row.id] {
                        guard stagedRows.contains(row.id) else { return false }
                        if known != row {
                            lookup.revisions.bump(row.id)
                            lookup.rows[row.id] = row
                        }
                    } else {
                        lookup.revisions.bump(row.id)
                        lookup.rows[row.id] = row
                        stagedRows.insert(row.id)
                    }
                    if let job = lookup.job(for: row.id) { jobs.append(job) }
                }
            }
            if !jobs.isEmpty {
                let made = lookup.layouts
                let batch = jobs
                stageLayouts.append(Task { @MainActor in await made.prepared(batch) })
            }
            return true
        }
        func build(from start: Int) -> Int? {
            let left = max(0.0005, share() - (CACurrentMediaTime() - began))
            let built = builder.buildAhead(turns: turns, range: range, from: start, budget: .seconds(left), pendingPermission: permission,
                                           askOpen: askOpen, permissionBarHidden: barHidden, earlierHistory: earlierHistory,
                                           startLabels: startLabels, folds: { disclosures.isOpen($0) })
            guard !built.isEmpty, take(built, at: start) else { return nil }
            return start + built.count
        }
        var diffsSeen = builder.diffs.version
        var at = range.lowerBound
        while at < range.upperBound {
            guard let next = build(from: at) else { return false }
            at = next
            if at < range.upperBound || spent() {
                guard await nextFrame() else { return false }
            }
        }
        // An edit's diff is computed off the main thread, and its turn is built again when the diff is
        // in. Built before that, the turn would go in as it is and change in the list (one more
        // reload, and its rows waiting for their new heights): the page waits for its diffs, briefly.
        let diffsBy = CACurrentMediaTime() + Self.stageDiffSeconds
        while builder.aheadWaitsForDiff, CACurrentMediaTime() < diffsBy {
            guard await nextFrame() else { return false }
            guard builder.diffs.version != diffsSeen else { continue }
            diffsSeen = builder.diffs.version
            at = range.lowerBound
            while at < range.upperBound {
                guard let next = build(from: at) else { return false }
                at = next
                if at < range.upperBound, spent() {
                    guard await nextFrame() else { return false }
                }
            }
        }
        landSlice(cpuStart)
        for task in stageLayouts { await task.value }
        guard holds() else { return false }
        began = CACurrentMediaTime()
        cpuStart = ChatPerfSignal.cpuMs()

        // The SwiftUI rows among them: a kept height, or a measure here.
        let cellWidth = layout.columnWidth
        // What went to measuring in the frame going on.
        var measuring = 0.0
        for turn in page {
            for row in turn.rows {
                let revision = revisions[row.id] ?? 0
                guard steadyHosted(row, revision: revision) else { continue }
                let state = ChatSteadyHeights.State(revision: revision, fold: lookup.fold(row), hosted: true)
                if steady.height(row.id, state) != nil { continue }
                if let kept = keptHeight(row, fold: state.fold) {
                    steady.note(row.id, state, height: kept)
                    continue
                }
                if spent() || (measuring >= Self.stageMeasureBudget && isMoving) {
                    guard await nextFrame() else { return false }
                    measuring = 0
                }
                let measureStart = CACurrentMediaTime()
                let height = steady.measure(row, context: lookup.context, width: cellWidth)
                measuring += CACurrentMediaTime() - measureStart
                steady.note(row.id, state, height: height)
                keepHeight(row, fold: state.fold, height: height)
                ChatPerfSignal.count("chat.landMeasures")
                #if DEBUG
                landing?.measures += 1
                #endif
            }
        }
        if spent() {
            guard await nextFrame() else { return false }
        }

        // Each turn weighed as `reload` weighs it: its rows' layout items, at their real heights.
        let width = max(layout.columnWidth - 40, 100)
        var ids: [String] = []
        for turn in page {
            var turnIDs: [String] = []
            var turnItems: [ChatTranscriptLayout.Item] = []
            var turnUnready: Set<String> = []
            turnIDs.reserveCapacity(turn.rows.count)
            turnItems.reserveCapacity(turn.rows.count)
            for row in turn.rows {
                let revision = revisions[row.id] ?? 0
                let fold = lookup.fold(row)
                var estimate: CGFloat = 0
                var exact = false
                let hosted = steadyHosted(row, revision: revision)
                let state = ChatSteadyHeights.State(revision: revision, fold: fold, hosted: hosted)
                if hosted, let known = steady.height(row.id, state) {
                    estimate = known
                    layout.seed(row.id, revision: revision, fold: fold, height: known, width: layout.columnWidth)
                } else if !hosted, let native = lookup.layouts.height(row.id, revision: revision, expanded: lookup.expanded(row.id)) {
                    estimate = native
                    exact = true
                    steady.note(row.id, state, height: native)
                } else {
                    estimate = row.estimatedHeight(width: width)
                    turnUnready.insert(row.id)
                }
                turnIDs.append(row.id)
                turnItems.append(.init(id: row.id, revision: revision, gap: row.gap, estimate: estimate, exact: exact, fold: fold))
            }
            shownTurns[turn.turnID] = ShownTurn(generation: turn.generation, ids: turnIDs, items: turnItems, rows: turn.rows,
                                                unready: turnUnready)
            ids += turnIDs
        }
        queueWarmUp(ids)
        // The next frame is the reload's.
        landSlice(cpuStart)
        await DisplayFrame.next()
        return epoch == stageEpoch && lookup.layouts.environment == environment
    }

    /// A slice of main-thread work a page landing caused ended: `cpuStart` is the thread's CPU time
    /// (`ChatPerfSignal.cpuMs`) when it began. The scroll bench sums `chat.landCpuMs` per frame.
    private func landSlice(_ cpuStart: Double) {
        #if DEBUG
        let ms = ChatPerfSignal.cpuMs() - cpuStart
        ChatPerfSignal.count("chat.landCpuMs", ms)
        var open = landing ?? Landing()
        open.slices += 1
        open.cpuMs += ms
        open.worstMs = max(open.worstMs, ms)
        landing = open
        #endif
    }

    #if DEBUG
    /// A reload ended: counted for the landing going on when turns waited before it, wait after it,
    /// or went in above the list during it. The reload after which none waits ends the landing, and
    /// the landing's totals go out as one `chat.landing` event (the scroll bench prints each).
    private func noteLandingReload(cpuStart: Double, waited: Int, measures: Int, madeNow: Int, applies: Int, wasLoaded: Bool, cause: String) {
        guard steady != nil else { return }
        let waiting = steadyWaitingTurns + steadyWaitingBelow
        guard waited > 0 || waiting > 0 || landEntered > 0 else { return }
        landSlice(cpuStart)
        ChatPerfSignal.count("chat.landReloads")
        var open = landing ?? Landing()
        if !wasLoaded { open.opens = true }
        open.reloads += 1
        open.causes[cause, default: 0] += 1
        open.turns += landEntered
        if tailed { open.tails += 1 }
        let applied = snapshotApplies - applies
        if applied > 0 {
            open.applies += applied
            ChatPerfSignal.count("chat.landApplies", Double(applied))
        }
        if open.order.count < 12 { open.order.append("\(cause):\(waited)>\(waiting)e\(landEntered)a\(applied)\(tailed ? "t" : "")") }
        let measured = (steady?.measures ?? 0) - measures
        if measured > 0 {
            open.measures += measured
            ChatPerfSignal.count("chat.landMeasures", Double(measured))
        }
        let made = lookup.layouts.madeNow - madeNow
        if made > 0 {
            open.madeNow += made
            ChatPerfSignal.count("chat.landMadeNow", Double(made))
        }
        landing = open
        guard waiting == 0, stagedTurns.isEmpty else { return }
        landing = nil
        ChatPerfSignal.count(open.opens ? "chat.landingsOpen" : "chat.landings")
        let causes = open.causes.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
        ChatPerfSignal.event("chat.landing", String(format: "kind=%@ turns=%d reloads=%d applies=%d measures=%d madeNow=%d kept=%d slices=%d cpuMs=%.1f worstMs=%.1f wallMs=%.0f tails=%d endTail=%d following=%d causes=%@ order=%@",
                                                    open.opens ? "open" : (landsWhole ? "whole" : "steps"), open.turns, open.reloads, open.applies,
                                                    open.measures, open.madeNow, open.kept, open.slices, open.cpuMs, open.worstMs,
                                                    (CACurrentMediaTime() - open.began) * 1000, open.tails, tailed ? 1 : 0, surface.following ? 1 : 0,
                                                    causes, open.order.joined(separator: "|")))
    }

    /// Turns waited `steadyWaitSeconds`: which of their rows have no height, and why not.
    private func noteWaitingRows() {
        var parts: [String] = []
        for (turnID, turn) in shownTurns where !committedTurns.contains(turnID) && !turn.unready.isEmpty {
            for id in turn.ids where turn.unready.contains(id) && parts.count < 8 {
                guard let row = rows[id] else {
                    parts.append("gone")
                    continue
                }
                let revision = revisions[id] ?? 0
                let open = lookup.expanded(id)
                parts.append("\(row.costKind)/native\(lookup.eligible(row) ? 1 : 0)/laid\(lookup.layouts.has(id, revision: revision, expanded: open) ? 1 : 0)"
                    + "/height\(lookup.layouts.height(id, revision: revision, expanded: open) != nil ? 1 : 0)/pending\(steadyPending(id) != nil ? 1 : 0)"
                    + "/job\(lookup.job(for: id) != nil ? 1 : 0)")
            }
        }
        ChatPerfSignal.event("chat.waitRows", "queue\(steady?.waiting ?? 0) batches\(wholeBatches) turns\(steadyWaitingTurns)+\(steadyWaitingBelow) " + parts.joined(separator: ","))
    }

    /// SwiftUI rows measured from the queue in one frame, for turns that wait to go in.
    private func landMeasured(_ cpuStart: Double, _ rows: Int) {
        guard steadyWaitingTurns + steadyWaitingBelow > 0 || landing != nil else { return }
        landSlice(cpuStart)
        landing?.measures += rows
        ChatPerfSignal.count("chat.landMeasures", Double(rows))
    }
    #endif

    // MARK: Inspection (tests)

    /// Row `id`'s cell, when it is on screen.
    /// A changed row can be drawn again without the data source: it has no cell on screen, or a
    /// native cell whose height its layout already knows (so no cell has to measure itself; a
    /// SwiftUI row, or a native one still waiting for its layout, goes through a snapshot apply).
    private func redrawsInPlace(_ id: String) -> Bool {
        guard let cell = cell(for: id) else { return true }
        guard cell is ChatNativeRowCell, let row = layout.row(of: id), row < layout.items.count else { return false }
        return layout.items[row].exact
    }

    /// Draws `id`'s current state into the cell that shows it (the data source's registration does
    /// the same for a cell it dequeues).
    private func redraw(_ cell: UICollectionViewCell, _ id: String) {
        if let native = cell as? ChatNativeRowCell {
            lookup.configureNative(native, id: id)
        } else if let hosted = cell as? ChatRowCell {
            lookup.configure(hosted, id: id)
        }
    }

    func cell(for id: String) -> UICollectionViewCell? {
        dataSource.indexPath(for: id).flatMap { collectionView.cellForItem(at: $0) }
    }

    /// The rows whose cells are on screen, top first.
    var visibleRowIDs: [String] {
        collectionView.indexPathsForVisibleItems.sorted().compactMap { dataSource.itemIdentifier(for: $0) }
    }

    func row(_ id: String) -> ChatRow? { rows[id] }

    #if DEBUG
    /// The scroll bench: the disclosures of the native rows on screen (a tool row, a group, a thought,
    /// a "Worked for" line, a long diff), each with its row and where its line is in the content.
    func benchDisclosures() -> [(key: String, id: String, y: CGFloat)] {
        var out: [(key: String, id: String, y: CGFloat)] = []
        for id in visibleRowIDs {
            guard let cell = cell(for: id) as? ChatNativeRowCell, !cell.isHidden else { continue }
            for area in cell.benchHits {
                if case .toggle(let key) = area.hit { out.append((key, id, cell.frame.minY + area.frame.minY)) }
            }
        }
        return out
    }

    /// The scroll bench taps disclosure `key` of row `id`: the native row's own tap action when it has
    /// one for the key, else what the open row's SwiftUI button calls (`toggleDisclosure`, with the
    /// transcript's hold). Which of the two it was.
    func benchToggle(_ key: String, row id: String) -> String {
        if let cell = cell(for: id) as? ChatNativeRowCell, cell.benchHits.contains(where: { $0.hit == .toggle(key) }) {
            cell.perform(.toggle(key))
            return "native"
        }
        let disclosures = surface.disclosures
        let open = disclosures.isOpen(key) ?? false
        toggleDisclosure(lookup.context.foldHold, key: key, in: disclosures) { disclosures.set(key, !open) }
        return "hosted"
    }

    /// The scroll bench: the code cards on screen that are cut short ("Show all N lines").
    func benchCappedRows() -> [(id: String, y: CGFloat)] {
        visibleRowIDs.compactMap { id in
            guard let cell = cell(for: id) as? ChatNativeRowCell, !cell.isHidden, cell.benchCapped else { return nil }
            return (id, cell.frame.minY)
        }
    }

    /// The scroll bench taps "Show all N lines" on row `id`'s card (the button's own action).
    func benchShowAll(_ id: String) -> Bool {
        guard let cell = cell(for: id) as? ChatNativeRowCell, cell.benchCapped else { return false }
        cell.benchShowAll()
        return true
    }

    /// Row `id` measured off screen now (the scroll bench: which of a seed and a cell that disagree is right).
    func benchTrace(_ id: String) -> String { steady?.trace[id]?.joined(separator: "; ") ?? "" }

    /// Where the list's layout has row `id` (a row off screen has no cell).
    func benchTop(of id: String) -> CGFloat? { layout.top(of: id) }
    func benchHeight(of id: String) -> CGFloat? { layout.height(of: id) }
    var benchLandsWhole: Bool { landsWhole }
    /// The reader's row as a relayout would hold it now (the bench watches the same row).
    func benchReader() -> (id: String, depth: CGFloat?)? { readerPlace().map { ($0.id, $0.depth) } }

    /// The first row in the list whose id starts with `prefix` (the bench names a row by what its lines print).
    func benchRowID(prefix: String) -> String? { rows.keys.filter { $0.hasPrefix(prefix) && layout.row(of: $0) != nil }.min() }

    func benchMeasure(_ id: String) -> CGFloat? {
        guard let steady, let row = rows[id] else { return nil }
        return steady.measure(row, context: lookup.context, width: layout.columnWidth)
    }
    #endif

    // MARK: Warm-up

    /// Row kinds whose first draw happened (or was warmed): a kind's first cell made its labels'
    /// GPU text path and glyph caches on the frame it scrolled in (a 250-280 ms frame with the
    /// main thread idle, early in a first scroll). One off-screen cell per kind, drawn while the
    /// list rests, takes that cost before anyone scrolls (as the Feed's warm-up does).
    private var warmedKinds: Set<String> = []
    private var warmQueue: [String] = []
    private var warmScheduled = false
    private lazy var warmCell = ChatNativeRowCell(frame: .zero)
    /// Set once the screen has appeared: warming during the push competes with its frames.
    private var warmUpAllowed = false

    func allowWarmUp() {
        warmUpAllowed = true
        pumpWarmUp()
    }

    private func queueWarmUp(_ ids: [String]) {
        warmUpOffers += ids.count
        for id in ids where lookup.isNativeCandidate(id) {
            guard let key = lookup.rows[id]?.nativeReuseKey, warmedKinds.insert(key).inserted else { continue }
            warmQueue.append(id)
        }
        pumpWarmUp()
    }

    private func pumpWarmUp() {
        guard warmUpAllowed, !warmScheduled, !warmQueue.isEmpty else { return }
        warmScheduled = true
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.warmScheduled = false
                // Not while the list moves: a warm-up draw is the cost it saves a later frame.
                if self.collectionView.isTracking || self.collectionView.isDecelerating {
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(200))
                        self?.pumpWarmUp()
                    }
                    return
                }
                let id = self.warmQueue.removeFirst()
                if self.lookup.rows[id] != nil, self.lookup.isNative(id) {
                    let cell = self.warmCell
                    let width = self.layout.columnWidth
                    cell.frame = CGRect(x: 0, y: 0, width: width, height: max(self.layout.knownHeight(of: id)?.height ?? 120, 44))
                    cell.overrideUserInterfaceStyle = self.collectionView.traitCollection.userInterfaceStyle
                    self.lookup.configureNative(cell, id: id)
                    cell.layoutIfNeeded()
                    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
                    _ = renderer.image { context in cell.layer.render(in: context.cgContext) }
                }
                self.pumpWarmUp()
            }
        }
    }

    /// The transcript row that draws Find in Chat's block `key` (`AgentChatFind.promptKey`:
    /// the turn's prompt bubble; `AgentChatFind.steerKey`: a steered message's row;
    /// `AgentChatFind.blockKey`: one block of an answer).
    static func rowID(findBlock key: String) -> String {
        guard let bar = key.lastIndex(of: "|") else { return key }
        let owner = key[..<bar], part = key[key.index(after: bar)...]
        if part == "steer" { return String(owner) }
        return part == "prompt" ? "u-\(owner)" : "\(owner)#\(part)"
    }

    /// The id the store marks replayed for this row (`TurnRow.id`, or the turn's).
    private static func storeID(_ row: ChatRow) -> String {
        if case .block = row.kind, let hash = row.id.firstIndex(of: "#") { return String(row.id[..<hash]) }
        // A prompt and the Chief's view over it (`cx-`) are the turn's.
        if row.id.hasPrefix("u-") || row.id.hasPrefix("cx-") { return row.turnID }
        return row.id
    }
}

/// One SwiftUI cell registration per row kind (separate reuse pools).
@MainActor
final class ChatHostedRegistrations {
    private var registrations: [String: UICollectionView.CellRegistration<ChatRowCell, String>] = [:]
    private let fallback: UICollectionView.CellRegistration<ChatRowCell, String>
    /// Native cells, one reuse pool per kind: a reused cell already has the views its kind draws.
    private var native: [String: UICollectionView.CellRegistration<ChatNativeRowCell, String>] = [:]
    private let nativeFallback: UICollectionView.CellRegistration<ChatNativeRowCell, String>
    private let lookup: ChatRowLookup

    func dequeueNative(_ view: UICollectionView, _ indexPath: IndexPath, _ id: String) -> UICollectionViewCell {
        let registration = lookup.rows[id].flatMap { native[$0.nativeReuseKey] } ?? nativeFallback
        return view.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
    }

    init(lookup: ChatRowLookup) {
        self.lookup = lookup
        nativeFallback = UICollectionView.CellRegistration<ChatNativeRowCell, String> { [weak lookup] cell, _, id in
            lookup?.configureNative(cell, id: id)
        }
        for key in ChatRow.nativeReuseKeys {
            native[key] = UICollectionView.CellRegistration<ChatNativeRowCell, String> { [weak lookup] cell, _, id in
                lookup?.configureNative(cell, id: id)
            }
        }
        fallback = UICollectionView.CellRegistration<ChatRowCell, String> { [weak lookup] cell, _, id in
            lookup?.configure(cell, id: id)
        }
        for key in ChatRow.hostedReuseKeys {
            registrations[key] = UICollectionView.CellRegistration<ChatRowCell, String> { [weak lookup] cell, _, id in
                lookup?.configure(cell, id: id)
            }
        }
    }

    func dequeue(_ view: UICollectionView, _ indexPath: IndexPath, _ id: String) -> UICollectionViewCell {
        let key = lookup.reuseKey(id)
        let registration = registrations[key] ?? fallback
        return view.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
    }
}

/// The rows by id and their environment, read by the cell registration.
@MainActor
final class ChatRowLookup {
    var rows: [String: ChatRow] = [:]
    var revisions = ChatRowRevisions()
    var context: ChatRowContext
    weak var layout: ChatTranscriptLayout?
    let layouts = ChatNativeLayouts()
    var showAll: (String) -> Void = { _ in }
    /// `chat.rowText` = picture: the native rows' text drawn ahead (nil: labels draw it, as before).
    let pictures: ChatRowPictures? = ChatRowText.mode == .picture ? ChatRowPictures() : nil
    /// What the pictures are drawn for: the list's traits, and with the layouts' environment their
    /// look, hashed once each time the list asks (`ChatTranscriptList.picturesAhead`).
    private(set) var pictureTraits: UITraitCollection?
    private var pictureLook: Int?

    func setPictureTraits(_ traits: UITraitCollection) {
        pictureTraits = traits
        let before = pictureLook
        defer {
            // Another look, scale, width, text size or wrap setting: the pictures kept are of none of the rows as they stand.
            if before != nil, before != pictureLook { pictures?.reset() }
        }
        guard let environment = layouts.environment else {
            pictureLook = nil
            return
        }
        var hasher = Hasher()
        hasher.combine(ChatRowText.look(traits))
        hasher.combine(traits.displayScale)
        hasher.combine(environment)
        pictureLook = hasher.finalize()
    }

    /// The key of row `id`'s pictures as the row stands now.
    func pictureKey(_ id: String) -> ChatRowPictures.Key? {
        guard let look = pictureLook else { return nil }
        return ChatRowPictures.Key(id: id, revision: revisions[id] ?? 0, expanded: expanded(id), look: look)
    }

    /// The native rows among `ids` (nearest the reader first) whose text is drawn ahead: as many as
    /// the pictures' budget holds (`window`), those of them not drawn yet (`jobs`), and the rows
    /// with no layout yet, which are laid out first (`missing`).
    /// `covered`: how many of `ids`, from the first, the budget had room for.
    func pictureWindow(_ ids: [String]) -> (window: [ChatRowPictures.Key], jobs: [ChatRowPictures.Job], missing: [String], covered: Int) {
        guard let pictures, let traits = pictureTraits else { return ([], [], [], ids.count) }
        let scale = max(traits.displayScale, 1)
        var window: [ChatRowPictures.Key] = [], jobs: [ChatRowPictures.Job] = [], missing: [String] = []
        var bytes = 0
        let budget = pictures.budget * 85 / 100
        var covered = ids.count
        for (index, id) in ids.enumerated() {
            guard let key = pictureKey(id) else { continue }
            // Drawn or on its way: only its place in the window is noted.
            if let known = pictures.bytes(key) {
                bytes += known
                guard bytes <= budget else {
                    covered = index
                    break
                }
                window.append(key)
                continue
            }
            guard let row = rows[id], eligible(row) else { continue }
            guard layouts.has(id, revision: key.revision, expanded: key.expanded) else {
                missing.append(id)
                continue
            }
            guard let layout = layouts.made(id) else { continue }
            let texts = layout.pictureTexts
            bytes += texts.reduce(0) { $0 + ChatRowPictures.bytes($1.frame.size, scale: scale) }
            guard bytes <= budget else {
                covered = index
                break
            }
            window.append(key)
            jobs.append(ChatRowPictures.Job(key: key, texts: texts, scale: scale, traits: traits))
        }
        return (window, jobs, missing, covered)
    }

    /// Row `id` has the layout its pictures are drawn from.
    func pictureReady(_ id: String) -> Bool {
        guard let key = pictureKey(id) else { return false }
        return layouts.has(id, revision: key.revision, expanded: key.expanded)
    }

    /// The cell type each row was last configured in (true: native).
    var shownNative: [String: Bool] = [:]
    /// The reuse pool each row's cell came from (a reconfigure must use the same one).
    var shownPool: [String: String] = [:]
    /// Rows changed since a cell last drew them, with no cell on screen when they changed: a cell
    /// made ahead for one is drawn again before it shows (`ChatTranscriptList.willDisplay`).
    var stale: Set<String> = []

    /// The pool the data source dequeues `id` from now.
    func pool(for id: String) -> String {
        guard let row = rows[id] else { return "" }
        return isNative(id) ? "N:" + row.nativeReuseKey : "H:" + row.hostedReuseKey
    }
    /// The viewed files each edited-files card was last drawn with.
    var viewedShown: [String: Set<Int>] = [:]
    /// The row holding Find in Chat's current match (`ChatTranscriptList.rowID(findBlock:)`).
    var findMarked: String?

    func expanded(_ id: String) -> Bool {
        guard let row = rows[id] else { return false }
        switch row.kind {
        case .edit(let call, _): return context.surface.disclosures.isOpen("diff-\(call.id)") ?? false
        default: return context.surface.disclosures.isOpen("code-\(id)") ?? false
        }
    }

    func isNativeCandidate(_ id: String) -> Bool { rows[id].map(eligible) ?? false }

    /// The states of the disclosures the row draws (`ChatTranscriptLayout.Item.fold`): a tool row's
    /// output, a group and its calls' outputs, a thought, a long diff or a code card shown in full.
    func fold(_ row: ChatRow) -> Int {
        let disclosures = context.surface.disclosures
        var hasher = Hasher()
        switch row.kind {
        case .tool(let call):
            hasher.combine(disclosures.isOpen("tool-\(call.id)"))
        case .toolGroup(let calls, _):
            hasher.combine(disclosures.isOpen("group-\(calls.first?.id ?? "")"))
            for call in calls { hasher.combine(disclosures.isOpen("tool-\(call.id)")) }
        case .thought:
            hasher.combine(disclosures.isOpen("thought-\(row.id)"))
        case .worked(let line):
            hasher.combine(line.open)
        case .backgroundLine(let line):
            hasher.combine(line.open)
        case .prompt:
            hasher.combine(disclosures.isOpen(PromptFold.key(rowID: row.id)))
        case .chiefContext:
            hasher.combine(disclosures.isOpen("chiefContext-\(row.id)"))
        case .whoElse(let id, _):
            hasher.combine(disclosures.isOpen(WhoElseCard.disclosureKey(id)))
        case .edit(let call, _):
            // A running edit draws as its tool row.
            hasher.combine(disclosures.isOpen("diff-\(call.id)"))
            hasher.combine(disclosures.isOpen("tool-\(call.id)"))
        default:
            hasher.combine(disclosures.isOpen("code-\(row.id)"))
        }
        return hasher.finalize()
    }

    /// Drawn natively: a native kind in its resting state (an open tool row, group or thought
    /// shows its SwiftUI view).
    func eligible(_ row: ChatRow) -> Bool {
        let disclosures = context.surface.disclosures
        return ChatNativeEligibility.drawsNatively(row, accessibilitySize: layouts.environment?.category.isAccessibilityCategory ?? false,
                                                   wrapCode: layouts.environment?.wrapCode ?? false, more: ChatListEngine.moreNativeKinds,
                                                   isOpen: { disclosures.isOpen($0) }, isSettling: { disclosures.isSettling($0) })
    }

    /// A native row has a layout (made now if it has none; math stays SwiftUI).
    func isNative(_ id: String) -> Bool {
        guard let row = rows[id], eligible(row), layouts.environment != nil else { return false }
        return layouts.makeNow(row, revision: revisions[id] ?? 0, expanded: expanded(id)) != nil
    }

    func job(for id: String) -> ChatNativeLayouts.Job? {
        guard let row = rows[id], eligible(row) else { return nil }
        let revision = revisions[id] ?? 0
        let open = expanded(id)
        guard !layouts.has(id, revision: revision, expanded: open) else { return nil }
        return ChatNativeLayouts.Job(id: id, revision: revision, kind: row.kind, expanded: open)
    }

    func reuseKey(_ id: String) -> String { rows[id]?.hostedReuseKey ?? "other" }

    func configureNative(_ cell: ChatNativeRowCell, id: String) {
        let began = CACurrentMediaTime()
        let openMark = ChatOpenTrace.mark()
        defer {
            ChatOpenTrace.end("cell.native", openMark)
            ChatPerfSignal.count("chat.cellNative")
            ChatPerfSignal.count("chat.cellNativeMs", (CACurrentMediaTime() - began) * 1000)
        }
        stale.remove(id)
        // A reused cell measures nothing for this row until it draws it.
        cell.shown = nil
        guard let row = rows[id], let native = layouts.makeNow(row, revision: revisions[id] ?? 0, expanded: expanded(id)) else { return }
        // The layout's width is the cell's less its 20 pt margins (`environmentChanged`).
        cell.layoutWidth = (layouts.environment?.width ?? -40) + 40
        shownNative[id] = true
        shownPool[id] = "N:" + row.nativeReuseKey
        #if DEBUG
        let start = CACurrentMediaTime()
        let cpu = ChatRowCost.isEnabled ? ChatRowCost.cpuSeconds() : 0
        if ChatRowCost.isEnabled {
            cell.costKind = row.costKind
            ChatRowCost.current = row.costKind
            let texts = native.pictureTexts
            ChatRowCost.note(row.costKind, "labels", Double(texts.count))
            ChatRowCost.note(row.costKind, "chars", Double(texts.reduce(0) { $0 + $1.text.length }))
            ChatRowCost.note(row.costKind, "kpt2", Double(texts.reduce(0) { $0 + $1.frame.width * $1.frame.height }) / 1000)
        }
        defer {
            ChatRowCost.add(row.costKind, "config", CACurrentMediaTime() - start)
            if ChatRowCost.isEnabled { ChatRowCost.add(row.costKind, "configCpu", ChatRowCost.cpuSeconds() - cpu) }
        }
        #endif
        let context = context
        var actions = ChatNativeActions()
        actions.openLink = { url in context.open(url) }
        if case .block(let messageID, _) = row.kind { actions.message = { context.messageText(messageID) } }
        let showAll = showAll
        actions.showAll = { showAll(id) }
        ChatNativeRowActions.configure(&actions, row: row, context: context)
        if case .editedFiles(let changes) = row.kind { viewedShown[id] = actions.viewed }
        cell.shown = layout?.shownState(of: id)
        cell.apply(native, actions: actions, pictures: pictures.flatMap { pictures in pictureKey(id).map { ChatRowPictures.Ref(pictures: pictures, key: $0) } })
        cell.setFindMarked(id == findMarked)
        #if DEBUG
        ChatAccessibilityLog.log(kind: row.hostedReuseKey == "block" ? row.nativeReuseKey : row.hostedReuseKey, cell: cell)
        #endif
    }

    init(context: ChatRowContext) {
        self.context = context
    }

    func configure(_ cell: ChatRowCell, id: String) {
        let began = CACurrentMediaTime()
        let openMark = ChatOpenTrace.mark()
        defer {
            ChatOpenTrace.end("cell.hosted", openMark)
            ChatPerfSignal.count("chat.cellHosted")
            ChatPerfSignal.count("chat.cellHostedMs", (CACurrentMediaTime() - began) * 1000)
        }
        stale.remove(id)
        guard let row = rows[id] else { return }
        shownNative[id] = false
        shownPool[id] = "H:" + row.hostedReuseKey
        cell.known = layout?.knownHeight(of: id)
        cell.shown = layout?.shownState(of: id)
        cell.setFindMarked(id == findMarked)
        #if DEBUG
        let start = CACurrentMediaTime()
        let cpu = ChatRowCost.isEnabled ? ChatRowCost.cpuSeconds() : 0
        if ChatRowCost.isEnabled { cell.costKind = row.costKind }
        let censusKind = ChatHostedCensus.isOn ? row.censusKind : nil
        let censusCpu = censusKind == nil ? 0 : ChatHostedCensus.cpuMs()
        cell.censusKind = censusKind
        defer { if let censusKind { ChatHostedCensus.configured(censusKind, cpuMs: ChatHostedCensus.cpuMs() - censusCpu) } }
        defer {
            ChatRowCost.add(row.costKind, "config", CACurrentMediaTime() - start)
            if ChatRowCost.isEnabled {
                ChatRowCost.add(row.costKind, "configCpu", ChatRowCost.cpuSeconds() - cpu)
                // What the frame's commit would do for this row, done here to be counted under its
                // kind: SwiftUI builds the row's views and lays them out.
                let host = ChatRowCost.cpuSeconds()
                cell.contentView.setNeedsLayout()
                cell.contentView.layoutIfNeeded()
                ChatRowCost.add(row.costKind, "hostCpu", ChatRowCost.cpuSeconds() - host)
            }
        }
        #endif
        let context = context
        let keepsState = row.keepsViewState
        let marked = id == findMarked
        // Never inside an animation the list is running (the follow's rise to a growing answer, a
        // fold's spring): SwiftUI took it for the row's own change and animated the row's layout,
        // so the cell measured on the way (a tool group still as tall as with its finished call's
        // live line, 34 pt) and that was kept as the row's height.
        let configuration = UIHostingConfiguration {
            ChatRowTop {
                ChatRowView(row: row, context: context)

                    // VoiceOver hears which row holds Find in Chat's current match.
                    .accessibilityAddTraits(marked ? .isSelected : [])
                    // Rows whose views keep their own state (a question's answers, a code card shown in
                    // full) start fresh in a reused cell; the rest update in place.
                    .id(keepsState ? row.id : "reused")
            }
        }
        .margins(.horizontal, 20)
        .margins(.vertical, 0)
        UIView.performWithoutAnimation { cell.contentConfiguration = configuration }
    }
}

extension UICollectionViewCell {
    /// Find in Chat's mark on the row that holds the current match, for VoiceOver only. Nothing
    /// is painted behind the row: the find bar's count and the scroll to the row say where the
    /// match is (Aziz, 2026-12-05: the yellow block over a whole message was unnecessary).
    func setFindMarked(_ marked: Bool) {
        backgroundConfiguration = .clear()
        // VoiceOver hears the current match as selected, as the SwiftUI rows' find marks did.
        // Native rows set their elements' traits on every configure, so this is called after it.
        for case let element as NSObject in accessibilityElements ?? [] where !element.accessibilityTraits.contains(.button) {
            if marked {
                element.accessibilityTraits.insert(.selected)
            } else {
                element.accessibilityTraits.remove(.selected)
            }
        }
    }
}

extension ChatRow {
    /// Drawn by `ChatNativeRowCell` when its block has no math.
    var isNativeCandidate: Bool { ChatNativeEligibility.isCandidate(kind) }

    static let nativeReuseKeys = ["n-code", "n-table", "n-list", "n-text"] + hostedReuseKeys.map { "n-" + $0 }

    /// The native reuse pool.
    var nativeReuseKey: String {
        switch kind {
        case .block(_, let block):
            switch block.kind {
            case .code: "n-code"
            case .table: "n-table"
            case .list: "n-list"
            default: "n-text"
            }
        default: "n-" + hostedReuseKey
        }
    }

    static let hostedReuseKeys = ["prompt", "chiefContext", "incoming", "block", "thought", "worked", "tool", "toolGroup", "edit", "plan", "permission", "question",
                                  "subagents", "working", "editedFiles", "stopped", "failed", "actions", "nextStep", "whoElse", "other",
                                  "subagentOf", "subagentFooter", "backgroundLine"]

    /// The SwiftUI reuse pool: one per kind, so a reused cell keeps its view structure.
    var hostedReuseKey: String {
        switch kind {
        case .sessionStart: "other"
        case .prompt: "prompt"
        case .chiefContext: "chiefContext"
        case .incoming: "incoming"
        case .steer(let message): message.incoming == nil ? "prompt" : "incoming"
        case .block: "block"
        case .thought: "thought"
        case .worked: "worked"
        case .tool: "tool"
        case .toolGroup: "toolGroup"
        case .edit: "edit"
        case .permission: "permission"
        case .question: "question"
        case .subagents: "subagents"
        case .working: "working"
        case .editedFiles: "editedFiles"
        case .stopped: "stopped"
        case .failed: "failed"
        case .actions: "actions"
        case .nextStep: "nextStep"
        case .whoElse: "whoElse"
        case .notice: "notice"
        case .backgroundLine: "backgroundLine"
        case .subagentOf: "subagentOf"
        case .subagentFooter: "subagentFooter"
        }
    }

    /// Views of this row keep state of their own (`QuestionCard`'s answers, a code card, a
    /// failure's disclosure or an incoming stack's open lines).
    var keepsViewState: Bool {
        switch kind {
        case .question, .failed, .block, .nextStep, .incoming: true
        default: false
        }
    }

    #if DEBUG
    var costKind: String {
        switch kind {
        case .block(_, let block):
            switch block.kind {
            case .code: "code"
            case .table: "table"
            case .list: "list"
            case .heading: "heading"
            default: "para"
            }
        default: hostedReuseKey == "other" ? "sessionStart" : hostedReuseKey
        }
    }
    #endif

    /// A guess at the row's height before its cell measures it (rows far from the reader).
    func estimatedHeight(width: CGFloat) -> CGFloat {
        let perLine: CGFloat = 22
        func lines(_ text: String, chars: CGFloat = 8.6) -> CGFloat {
            let perRow = max(width / chars, 10)
            return text.split(separator: "\n", omittingEmptySubsequences: false)
                .reduce(0) { $0 + max(1, ceil(CGFloat($1.count) / perRow)) }
        }
        switch kind {
        case .sessionStart: return 46
        case .chiefContext: return 24
        case .prompt(let text, let attachments, _, _):
            // A reply's leading quote draws as its own block, 6 above the reply (UserBubble). Past
            // twenty lines it opens folded on them, with Show more (`PromptFold`).
            let drawn = NextStepAsk.replyQuote(text).map { (lines($0.quote) + lines($0.body)) * perLine + 6 } ?? lines(text) * perLine
            let folded = PromptFold.isLong(lines(text)) ? CGFloat(PromptFold.lines) * perLine + PromptFold.rowHeight : drawn
            return folded + 22 + (attachments.isEmpty ? 0 : 156)
        case .incoming(let incoming, let attachments, _):
            return (incoming.messages.count == 1 ? 46 + lines(incoming.text) * perLine : 46 + CGFloat(incoming.messages.count) * 40)
                + (attachments.isEmpty ? 0 : 156)
        case .steer(let message):
            if let incoming = message.incoming {
                return (incoming.messages.count == 1 ? 46 + lines(incoming.text) * perLine : 46 + CGFloat(incoming.messages.count) * 40)
                    + (message.attachments.isEmpty ? 0 : 156)
            }
            return lines(message.text) * perLine + 22 + (message.attachments.isEmpty ? 0 : 156)
        case .block(_, let block):
            switch block.kind {
            case .heading: return 30
            case .paragraph(let text), .quote(let text): return lines(text) * perLine
            case .list(let list): return list.items.reduce(0) { $0 + lines($1.text) * perLine + 8 }
            case .code(_, let code, _): return min(CGFloat(code.split(separator: "\n").count), 14) * 19 + 60
            case .table(let table): return CGFloat(table.rows.count + 1) * 41
            case .math: return 60
            case .rule: return 9
            }
        case .thought, .tool, .toolGroup, .working: return 32
        // One tool-row line; a long host line wraps.
        case .notice(let notice): return max(32, lines(notice.text, chars: 7.8) * 20 + 12)
        case .backgroundLine(let line): return max(32, lines(line.end.text, chars: 7.8) * 20 + 12)
        // The native line's own height (ChatNativeWidgets `worked`): 32, and its hairline 4 pt under it
        // when the answer follows. A third of a point off per line moved every row under it as each came
        // in (40 answer-only turns, one "Worked for" each).
        case .worked(let line): return line.empty || (line.alone && !line.open) ? 32 : 36 + 1 / 3.0
        case .edit(_, let files): return files == nil ? 44 : 44 + 12 * 19 + 20
        case .permission: return 120
        case .question: return 220
        case .subagents(let ids): return 45 + CGFloat(ids.count) * 52
        case .editedFiles(let changes): return 49 + CGFloat(changes.files.count) * 44
        case .stopped: return 18
        case .subagentOf: return 28
        case .subagentFooter: return 24
        case .failed: return 170
        case .actions: return 44
        case .nextStep(let ask, let answer, _): return answer == nil ? 96 + CGFloat(ask.options.count) * 50 : 64
        case .whoElse(_, let call):
            let rows = min(call.answer?.sessions.count ?? 0, WhoElseCall.rowsShown)
            return 32 + CGFloat(rows) * 48 + (call.hiddenCount(shown: rows) > 0 ? 32 : 0) + (call.unreachedNote == nil ? 0 : 20)
        }
    }
}
/// A row's SwiftUI content, pinned to the top of its cell (2026-11-04, the user: "the row itself
/// shouldn't move and it should only reveal whatever is under it"). The hosting view centered the
/// content in the cell whenever their heights differed, and while a disclosure opens or closes they
/// do: the cell takes its new height on the list's spring while the content's height animates on
/// SwiftUI's. The tapped line slid down and back while it opened, and up out of the clipped cell
/// while it closed. Pinned, the line stays where it is drawn and the cell's edge reveals the body.
/// Sizing (no height proposed) still gets the content's own height.
struct ChatRowTop: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let content = subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)) ?? .zero
        guard let height = proposal.height, height > 0, height.isFinite else { return content }
        return CGSize(width: proposal.width ?? content.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
#endif
