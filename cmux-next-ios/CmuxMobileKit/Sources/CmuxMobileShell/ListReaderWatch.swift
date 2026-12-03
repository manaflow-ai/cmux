// DEBUG and Demo builds only: the Workspaces stress suite's measure (WorkspacesStressUITests).
#if DEBUG
import CoreGraphics

/// Whether the row being read moves on screen in a way the person did not move the list
/// (the viewport principle under a busy Mac: rows arriving, leaving or entering Needs You above
/// the reader must not slide it, at rest or under a finger). Fed once a display frame; plain
/// values, so the rules are tested without UIKit (`ListReaderWatchTests`).
///
/// Read from the list's laid-out values (the reader's top in content space, the content offset)
/// and the finger's translation in the window, all of the same moment, never from what was drawn a
/// frame before (a measure of drawn positions against the pan saw the finger's own move a frame
/// late, as a shift: up to 57 pt per frame on stress run 46796549872).
///
/// Each frame is one ``Motion``:
/// - `still`: no finger moving, no coast, no bounce, no inset change. It counts once the list has
///   been still for `quietFrames` frames (the last step of a coast or an inset change lands on
///   either side of the display link). The reader may not move on screen at all.
/// - `dragging(delta)`: a finger drags the list 1:1 (inside its bounds, the pan already moving in
///   the last frame); `delta` is the finger's move this frame (down is positive). It counts at
///   once: the reader moves on screen by exactly `delta`. A finger resting on the list is
///   `dragging(0)`.
/// - `moving`: UIKit moves the list (a coast, a bounce or rubber band, the bars or the search
///   drawer changing its inset) or the finger lands or lifts. Not measured.
///
/// A counted frame's shift is how far the reader's move on screen (its move in content less the
/// offset's) differs from the finger's. A row drawn away from its laid-out place on screen once the
/// offset is still (`slide`: an animated apply sliding it under bounds that do not move with it) is
/// a shift too.
///
/// The reader is the list's rule (PagedList's, `PagedListController`): the first row at or below
/// the one being read that kept its place in the list order. A row that itself left for another
/// place (the reader going into Needs You) is not followed: the list keeps the row after it in
/// place, and that row is measured. Rows that kept their order are the longest run of the reader's
/// neighbours (`around` each side) still in increasing order; a slide moves every one of them, so
/// it still counts. `aboveChanges` counts the counted frames in which the rows above the reader
/// changed (which rows, in which order), so a run shows the load reached it.
struct ListReaderWatch: Equatable {
    enum Motion: Equatable {
        case still
        case dragging(CGFloat)
        case moving
    }

    /// Over this, a frame moved the reader (acceptance SB).
    static let shiftBar: CGFloat = 0.5
    /// Still frames after UIKit's or the finger's last move before still frames count.
    static let quietFrames = 2
    /// The reader's neighbours each side kept to tell a row that moved from rows that kept order.
    static let around = 3

    private(set) var samples = 0
    private(set) var draggedSamples = 0
    private(set) var shiftedFrames = 0
    private(set) var maxShift: CGFloat = 0
    private(set) var aboveChanges = 0
    /// The reader's neighbourhood in the list order last frame, the reader's place in it, and
    /// where the reader and the rows after it were laid out (their top in content space).
    private var window: [String] = []
    private var readerAt = 0
    private var lastY: [String: CGFloat] = [:]
    private var lastAbove = 0
    private var lastOffset: CGFloat = 0
    private var quiet = 0

    /// One display frame. `offset`: the content offset now. `order`: the list's rows in order now.
    /// `reader`: the row being read now (nil at the top of the list, where a new row shows at the
    /// top). `laid`: where a row is laid out now (its top in content space), nil when it is not
    /// laid out. `slide`: how far a row is drawn on screen from where it is laid out on screen (nil
    /// when not drawn).
    mutating func frame(_ motion: Motion, offset: CGFloat, order: [String], reader: String?,
                        laid: (String) -> CGFloat?, slide: (String) -> CGFloat? = { _ in nil }) {
        let finger: CGFloat?
        switch motion {
        case .still:
            quiet += 1
            finger = quiet > Self.quietFrames ? 0 : nil
        case .dragging(let delta):
            finger = delta
        case .moving:
            quiet = 0
            finger = nil
        }
        var place: [String: Int] = [:]
        for (index, id) in order.enumerated() { place[id] = index }
        if let finger, let measured = keptRow(place), let now = laid(measured.id) {
            let id = measured.id
            samples += 1
            if case .dragging = motion { draggedSamples += 1 }
            let onScreen = (now - offset) - (measured.y - lastOffset)
            var shift = abs(onScreen - finger)
            // Drawn away from its place only once the offset is still (the frame on screen is the
            // last one committed, which an offset change this frame has not reached yet).
            if abs(offset - lastOffset) < 0.01, let drawn = slide(id) { shift = max(shift, abs(drawn)) }
            maxShift = max(maxShift, shift)
            if shift > Self.shiftBar { shiftedFrames += 1 }
            if let index = place[id], Self.key(order[..<index]) != lastAbove { aboveChanges += 1 }
        }
        if let reader, let index = place[reader] {
            let low = max(0, index - Self.around)
            window = Array(order[low..<min(order.count, index + Self.around + 1)])
            readerAt = index - low
            lastY = [:]
            for id in window[readerAt...] { lastY[id] = laid(id) }
            lastAbove = Self.key(order[..<index])
        } else {
            window = []
        }
        lastOffset = offset
    }

    /// The row measured this frame and where it was laid out last frame: the first of the last
    /// reader and the rows after it that is still listed and kept its order among its neighbours.
    private func keptRow(_ place: [String: Int]) -> (id: String, y: CGFloat)? {
        guard !window.isEmpty else { return nil }
        let run = Self.keptOrder(window.map { place[$0] })
        for at in readerAt..<window.count where run.contains(at) {
            guard let y = lastY[window[at]] else { continue }
            return (window[at], y)
        }
        return nil
    }

    /// The places (in `indices`) of the longest run still in increasing order: the rows that kept
    /// their order. Nil indices (rows gone) are in no run. Ties keep the earlier rows.
    static func keptOrder(_ indices: [Int?]) -> Set<Int> {
        var best: [Int] = Array(repeating: 0, count: indices.count)
        var previous: [Int?] = Array(repeating: nil, count: indices.count)
        var end: Int?
        for at in indices.indices {
            guard let value = indices[at] else { continue }
            best[at] = 1
            for before in 0..<at {
                guard let earlier = indices[before], earlier < value, best[before] + 1 > best[at] else { continue }
                best[at] = best[before] + 1
                previous[at] = before
            }
            if end.map({ best[at] > best[$0] }) ?? true { end = at }
        }
        var run: Set<Int> = []
        var at = end
        while let current = at {
            run.insert(current)
            at = previous[current]
        }
        return run
    }

    /// A key of the rows above a row (their ids, in order): it changes exactly when they do.
    private static func key(_ above: ArraySlice<String>) -> Int {
        var hasher = Hasher()
        for id in above { hasher.combine(id) }
        return hasher.finalize()
    }

    /// The accessibility value a UI test reads.
    var summary: String {
        "samples=\(samples) dragged=\(draggedSamples) shifted=\(shiftedFrames) maxShift=\((maxShift * 10).rounded() / 10) above=\(aboveChanges)"
    }
}
#endif

#if os(iOS) && DEBUG
import CmuxMobileWorkspaces
import UIKit

/// `CMUX_MOBILE_LIST_READER_WATCH=1` (the list rig, `LIST_PASSES=0`): feeds `ListReaderWatch` from
/// the list on screen every display frame, and shows its counts as an invisible element
/// ("list.reader.watch", the counts as its label, set in the frame they change) for a UI test. The rows are a
/// diffable list's (`String` item ids): their order, their laid-out frames, and their cells'
/// presentation layers against the list's for a slide drawn while the offset is still. A list on
/// PagedList (its data source's items are the library's) is read through the rows its screen registers
/// (`ListRowsLookup`, by the list's accessibility identifier): its held rows in the order they are laid
/// out, their frames, and the cell drawn at each frame.
@MainActor
final class ListReaderWatchProbe: NSObject {
    private let find: () -> UIScrollView?
    private weak var list: UICollectionView?
    private var label: UILabel?
    private var link: CADisplayLink?
    private var watch = ListReaderWatch()
    private var lastTranslation: CGFloat = 0
    private var lastPanState: UIGestureRecognizer.State = .possible
    private var lastInBounds = false
    private var lastOffset: CGFloat = 0
    private var lastInset: UIEdgeInsets?
    /// The list was at its top (its newest rows) with no finger since: rows that arrive there keep
    /// the reader's place for a frame, then the list slides to them (PagedList's newest slide, its
    /// spring), as the old list showed them at once. That slide is the list following its newest
    /// rows, not a shift; it ends with a finger, or once the offset rests away from the top.
    private var followingNewest = false
    private var restingFrames = 0

    init(find: @escaping () -> UIScrollView?) {
        self.find = find
        super.init()
    }

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(step))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        label?.removeFromSuperview()
    }

    @objc private func step() {
        if list == nil, let found = find() as? UICollectionView, let window = found.window {
            list = found
            let label = UILabel(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
            label.isAccessibilityElement = true
            label.accessibilityIdentifier = "list.reader.watch"
            label.accessibilityLabel = ListReaderWatch().summary
            label.textColor = .clear
            label.isUserInteractionEnabled = false
            window.addSubview(label)
            self.label = label
        }
        guard let list, let rows = Self.rows(of: list) else { return }
        let pan = list.panGestureRecognizer
        let state = pan.state
        // In the window: a scroll view's own coordinates move with the finger.
        let translation = pan.translation(in: nil).y
        let offset = list.contentOffset.y
        let inset = list.adjustedContentInset
        let insetChanged = lastInset.map { $0 != inset } ?? false
        let top = -inset.top
        let bottom = max(top, list.contentSize.height - list.bounds.height + inset.bottom)
        let inBounds = offset >= top - 0.5 && offset <= bottom + 0.5
        let fingerDown = state == .began || state == .changed
        if fingerDown {
            followingNewest = false
        } else if offset <= top + 0.5 {
            followingNewest = true
            restingFrames = 0
        } else if followingNewest {
            restingFrames = abs(offset - lastOffset) < 0.01 ? restingFrames + 1 : 0
            if restingFrames > ListReaderWatch.quietFrames { followingNewest = false }
        }
        lastOffset = offset
        let motion: ListReaderWatch.Motion
        if followingNewest && !fingerDown {
            // The newest slide at the top (see `followingNewest`).
            motion = .moving
        } else if insetChanged || list.isDecelerating || !inBounds || !lastInBounds {
            // UIKit's own moves: a coast, a bounce or rubber band, the bars or the search drawer.
            motion = .moving
        } else if state == .changed, lastPanState == .changed {
            motion = .dragging(translation - lastTranslation)
        } else if state == .began || state == .changed || lastPanState == .began || lastPanState == .changed {
            // The finger lands or lifts.
            motion = .moving
        } else {
            motion = .still
        }
        lastTranslation = translation
        lastPanState = state
        lastInBounds = inBounds
        lastInset = inset
        let order = rows.order()
        watch.frame(motion, offset: offset, order: order, reader: reader(list, order: order, frame: rows.frame),
                    laid: { rows.frame($0)?.minY }, slide: { id in
            // On screen: the cell as drawn against the list's bounds as drawn, less the same as laid
            // out. An animated apply that moves the offset to keep a row in place animates the
            // bounds with the cells, so that row stays where it is on screen.
            guard let cell = rows.cell(id), let drawn = cell.layer.presentation(),
                  let bounds = list.layer.presentation() else { return nil }
            return (drawn.frame.minY - bounds.bounds.minY) - (cell.layer.frame.minY - list.layer.bounds.minY)
        })
        // Every frame it changes: a test reads the counts of the frame it asks in.
        let summary = watch.summary
        if let label, label.accessibilityLabel != summary {
            label.accessibilityLabel = summary
            label.superview?.bringSubviewToFront(label)
        }
    }

    /// The row PagedList anchors (`PagedListController.readingRowID`, its `captureAnchor`): the first
    /// row whose top shows below the bars. A row the top edge cuts is not the reader, whatever share
    /// of it shows: the list keeps the row after it in place, so the cut row's own height change
    /// moves only what is above the edge. Nil at the top of the list.
    private func reader(_ list: UICollectionView, order: [String], frame: (String) -> CGRect?) -> String? {
        let top = list.contentOffset.y + list.adjustedContentInset.top
        guard top > 0.5 else { return nil }
        return Self.reader(top: top, bottom: list.bounds.maxY, order: order, frame: frame)
    }

    /// The first of `order` whose top is at or below `top` and above `bottom` (the anchor rule).
    static func reader(top: CGFloat, bottom: CGFloat, order: [String], frame: (String) -> CGRect?) -> String? {
        for id in order {
            guard let rect = frame(id), rect.maxY > top, rect.minY < bottom else { continue }
            if rect.minY >= top - 0.5 { return id }
        }
        return nil
    }

    /// A list's rows, as the watch reads them: their ids in laid-out order, each one's frame in the
    /// list's content, and the cell drawn for it.
    struct Rows {
        let order: () -> [String]
        let frame: (String) -> CGRect?
        let cell: (String) -> UICollectionViewCell?
    }

    static func rows(of list: UICollectionView) -> Rows? {
        if let source = list.dataSource as? UICollectionViewDiffableDataSource<String, String> {
            return Rows(order: { source.snapshot().itemIdentifiers },
                        frame: { id in source.indexPath(for: id).flatMap { list.layoutAttributesForItem(at: $0)?.frame } },
                        cell: { id in source.indexPath(for: id).flatMap { list.cellForItem(at: $0) } })
        }
        guard let identifier = list.accessibilityIdentifier, let registered = ListRowsLookup.byIdentifier[identifier] else { return nil }
        // The control's frames are from the list's top edge: add the offset for the content's.
        let frame: (String) -> CGRect? = { id in registered.frame(id)?.offsetBy(dx: 0, dy: list.contentOffset.y) }
        return Rows(order: {
            registered.ids().compactMap { id in frame(id).map { (id, $0.minY) } }.sorted { $0.1 < $1.1 }.map(\.0)
        }, frame: frame, cell: { id in
            guard let rect = frame(id) else { return nil }
            return list.visibleCells.first { abs($0.frame.minY - rect.minY) < 0.5 && abs($0.frame.height - rect.height) < 0.5 }
        })
    }
}
#endif
