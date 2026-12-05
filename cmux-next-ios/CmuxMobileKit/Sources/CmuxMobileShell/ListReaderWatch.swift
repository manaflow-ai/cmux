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
/// offset and the row's own place are still (`slide`: an animated apply sliding it under bounds that
/// do not move with it) is a shift too. Not while either moved this frame: what is drawn is the last
/// frame committed, which that move has not reached yet (a row moved in content by the finger's
/// move, the offset unchanged, is drawn a frame behind its new place, stress run p1b-ss7). Not in the
/// `topFrames` frames after the list was at its top either: there a row arriving moves the rows on
/// screen (a new row shows at the top), and their animation may still run once a finger takes the
/// list off the top (each fast stress case's second sample, with the switch on and off).
///
/// The reader is the list's rule (`WorkspacesListController.restore`): the first row at or below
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
    /// Frames after the list was at its top in which a row drawn away from its place is not counted:
    /// a structure animation's 0.3 s at 120 Hz.
    static let topFrames = 40
    /// The reader's neighbours each side kept to tell a row that moved from rows that kept order.
    static let around = 3

    private(set) var samples = 0
    private(set) var draggedSamples = 0
    private(set) var shiftedFrames = 0
    private(set) var maxShift: CGFloat = 0
    private(set) var aboveChanges = 0
    /// The worst frame, and each frame over the bar (the first 64), with what `detail` said of the
    /// row then: a failing UI test says how the row was drawn away from its place.
    private(set) var worst = ""
    private(set) var shiftLog: [String] = []
    /// The reader's neighbourhood in the list order last frame, the reader's place in it, and
    /// where the reader and the rows after it were laid out (their top in content space).
    private var window: [String] = []
    private var readerAt = 0
    private var lastY: [String: CGFloat] = [:]
    private var lastAbove = 0
    private var lastOffset: CGFloat = 0
    private var quiet = 0
    /// Frames since the list was last at its top (no reader); `Int.max` when it never was.
    private var sinceTop = Int.max

    /// One display frame. `offset`: the content offset now. `order`: the list's rows in order now.
    /// `reader`: the row being read now (nil at the top of the list, where a new row shows at the
    /// top). `laid`: where a row is laid out now (its top in content space), nil when it is not
    /// laid out. `slide`: how far a row is drawn on screen from where it is laid out on screen (nil
    /// when not drawn).
    mutating func frame(_ motion: Motion, offset: CGFloat, order: [String], reader: String?,
                        laid: (String) -> CGFloat?, slide: (String) -> CGFloat? = { _ in nil },
                        detail: (String) -> String = { _ in "" }) {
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
            // Drawn away from its place only once the offset and the row's place are still (the frame
            // on screen is the last one committed, which a move this frame has not reached yet), and
            // not while an animation that began at the top of the list may still run.
            if abs(offset - lastOffset) < 0.01, abs(now - measured.y) < 0.01, sinceTop > Self.topFrames,
               let drawn = slide(id) { shift = max(shift, abs(drawn)) }
            if shift > maxShift {
                let how: String
                switch motion {
                case .still: how = "still"
                case .dragging(let delta): how = "drag\(Int(delta * 10))"
                case .moving: how = "moving"
                }
                let drawn = slide(id).map { "\(Int($0 * 10))" } ?? "nil"
                // Tenths of a point: on screen vs the finger, the offset's change, drawn vs laid out.
                worst = "n\(samples)|\(how)|\(id)|os\(Int(onScreen * 10))|do\(Int((offset - lastOffset) * 10))|sl\(drawn)|\(detail(id))"
            }
            maxShift = max(maxShift, shift)
            if shift > Self.shiftBar {
                shiftedFrames += 1
                if shiftLog.count < 64 { shiftLog.append("n\(samples):\(Int(shift * 10)):\(detail(id))") }
            }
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
        sinceTop = reader == nil ? 0 : (sinceTop == .max ? .max : sinceTop + 1)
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

    /// The counts, then the worst frame and the first frames over the bar (the UI test's label).
    var report: String {
        summary + (worst.isEmpty ? "" : " worst=\(worst) shifts=\(shiftLog.prefix(8).joined(separator: ","))")
    }
}
#endif

#if os(iOS) && DEBUG
import UIKit

/// `CMUX_MOBILE_LIST_READER_WATCH=1` (the list rig, `LIST_PASSES=0`): feeds `ListReaderWatch` from
/// the list on screen every display frame, and shows its counts as an invisible element
/// ("list.reader.watch", the counts as its label, set in the frame they change) for a UI test. The rows are a
/// diffable list's (`String` item ids): their order, their laid-out frames, and their cells'
/// presentation layers against the list's for a slide drawn while the offset is still.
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
    private var lastInset: UIEdgeInsets?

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
        guard let list, let source = list.dataSource as? UICollectionViewDiffableDataSource<String, String> else { return }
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
        let motion: ListReaderWatch.Motion
        if insetChanged || list.isDecelerating || !inBounds || !lastInBounds {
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
        let order = source.snapshot().itemIdentifiers
        watch.frame(motion, offset: offset, order: order, reader: reader(list, source), laid: { id in
            guard let path = source.indexPath(for: id) else { return nil }
            return list.layoutAttributesForItem(at: path)?.frame.minY
        }, slide: { id in
            // On screen: the cell as drawn against the list's bounds as drawn, less the same as laid
            // out. A live apply leaves a row that kept its place on screen with no animation at all
            // (the list's bounds never animate), so any difference here is a row drawn off its place.
            guard let path = source.indexPath(for: id), let cell = list.cellForItem(at: path),
                  let drawn = cell.layer.presentation(), let bounds = list.layer.presentation() else { return nil }
            return (drawn.frame.minY - bounds.bounds.minY) - (cell.layer.frame.minY - list.layer.bounds.minY)
        }, detail: { id in
            // The row's cell and the list each drawn off their model (tenths of a point), their
            // running animations, and the finger's flags.
            guard let path = source.indexPath(for: id), let cell = list.cellForItem(at: path) else { return "nocell" }
            let cellOff = cell.layer.presentation().map { $0.frame.minY - cell.layer.frame.minY } ?? 0
            let listOff = list.layer.presentation().map { $0.bounds.minY - list.layer.bounds.minY } ?? 0
            let listKeys = (list.layer.animationKeys() ?? []).joined(separator: "+")
            let cellKeys = (cell.layer.animationKeys() ?? []).joined(separator: "+")
            return "trk\(list.isTracking ? 1 : 0)drg\(list.isDragging ? 1 : 0)|cp\(Int(cellOff * 10))|bp\(Int(listOff * 10))|lk[\(listKeys)]|ck[\(cellKeys)]"
        })
        // Every frame it changes: a test reads the counts of the frame it asks in.
        let summary = watch.report
        if let label, label.accessibilityLabel != summary {
            label.accessibilityLabel = summary
            label.superview?.bringSubviewToFront(label)
        }
    }

    /// The first row at least half below the bars (`WorkspacesListController.readingAnchor`'s
    /// rule); nil at the top of the list.
    private func reader(_ list: UICollectionView, _ source: UICollectionViewDiffableDataSource<String, String>) -> String? {
        let top = list.contentOffset.y + list.adjustedContentInset.top
        guard top > 0.5 else { return nil }
        for path in list.indexPathsForVisibleItems.sorted() {
            guard let frame = list.layoutAttributesForItem(at: path)?.frame, frame.midY > top else { continue }
            return source.itemIdentifier(for: path)
        }
        return nil
    }
}
#endif
