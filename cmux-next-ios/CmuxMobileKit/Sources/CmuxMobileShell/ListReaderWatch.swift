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
/// offset's) differs from the finger's. A row drawn away from its laid-out place once the offset is
/// still (`slide`: an animated apply sliding it) is a shift too. `aboveChanges` counts the counted
/// frames in which the reader's place in the list changed, so a run shows the load reached it.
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

    private(set) var samples = 0
    private(set) var draggedSamples = 0
    private(set) var shiftedFrames = 0
    private(set) var maxShift: CGFloat = 0
    private(set) var aboveChanges = 0
    private var lastID: String?
    private var lastY: CGFloat = 0
    private var lastIndex = 0
    private var lastOffset: CGFloat = 0
    private var quiet = 0

    /// One display frame. `offset`: the content offset now. `reader`: the row being read now (nil
    /// at the top of the list, where a new row shows at the top). `laid`: where a row is laid out
    /// now (its top in content space) and its place in the list, nil when it is not listed or not
    /// laid out. `slide`: how far a row is drawn from where it is laid out (nil when not drawn).
    mutating func frame(_ motion: Motion, offset: CGFloat, reader: String?,
                        laid: (String) -> (y: CGFloat, index: Int)?, slide: (String) -> CGFloat? = { _ in nil }) {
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
        if let finger, let lastID, let now = laid(lastID) {
            samples += 1
            if case .dragging = motion { draggedSamples += 1 }
            let onScreen = (now.y - offset) - (lastY - lastOffset)
            var shift = abs(onScreen - finger)
            // Drawn away from its place only once the offset is still (the list's bounds are drawn
            // where they are laid out).
            if abs(offset - lastOffset) < 0.01, let drawn = slide(lastID) { shift = max(shift, abs(drawn)) }
            maxShift = max(maxShift, shift)
            if shift > Self.shiftBar { shiftedFrames += 1 }
            if now.index != lastIndex { aboveChanges += 1 }
        }
        if let reader, let now = laid(reader) {
            lastID = reader
            lastY = now.y
            lastIndex = now.index
        } else {
            lastID = nil
        }
        lastOffset = offset
    }

    /// The accessibility value a UI test reads.
    var summary: String {
        "samples=\(samples) dragged=\(draggedSamples) shifted=\(shiftedFrames) maxShift=\((maxShift * 10).rounded() / 10) above=\(aboveChanges)"
    }
}
#endif

#if os(iOS) && DEBUG
import UIKit

/// `CMUX_MOBILE_LIST_READER_WATCH=1` (the list rig, `LIST_PASSES=0`): feeds `ListReaderWatch` from
/// the list on screen every display frame, and shows its counts as an invisible element
/// ("list.reader.watch", the counts as its label, every 10 frames) for a UI test. The rows are a
/// diffable list's (`String` item ids): their laid-out frames, and their cells' presentation
/// layers for a slide drawn while the offset is still.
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
    private var frames = 0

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
        let snapshot = source.snapshot()
        var starts: [String: Int] = [:]
        var running = 0
        for section in snapshot.sectionIdentifiers {
            starts[section] = running
            running += snapshot.numberOfItems(inSection: section)
        }
        watch.frame(motion, offset: offset, reader: reader(list, source), laid: { id in
            guard let path = source.indexPath(for: id), let frame = list.layoutAttributesForItem(at: path)?.frame,
                  let section = source.sectionIdentifier(for: path.section) else { return nil }
            return (frame.minY, (starts[section] ?? 0) + path.item)
        }, slide: { id in
            guard let path = source.indexPath(for: id), let cell = list.cellForItem(at: path),
                  let drawn = cell.layer.presentation() else { return nil }
            return drawn.frame.minY - cell.layer.frame.minY
        })
        frames += 1
        if frames % 10 == 0, let label {
            label.accessibilityLabel = watch.summary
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
