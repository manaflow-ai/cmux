// DEBUG and Demo builds only: the Workspaces stress suite's measure (WorkspacesStressUITests).
#if DEBUG
import CoreGraphics

/// Whether the row being read moves on screen in a frame the person did not move the list
/// (the viewport principle under a busy Mac: rows arriving, leaving or entering Needs You above
/// the reader must not slide it). Fed once a display frame; plain values, so the rules are tested
/// without UIKit (`ListReaderWatchTests`).
///
/// A frame counts (`samples`) when the person did not move the list since the last frame (no finger
/// moving, no coast: a resting finger counts) and the row read in the last frame is still drawn.
/// Its shift is how far that row's drawn top moved; `aboveChanges` counts the counted frames in
/// which rows above it changed (its place in the list did), so a run shows the load reached it.
struct ListReaderWatch: Equatable {
    /// Over this, a frame moved the reader (acceptance SB).
    static let shiftBar: CGFloat = 0.5

    private(set) var samples = 0
    private(set) var shiftedFrames = 0
    private(set) var maxShift: CGFloat = 0
    private(set) var aboveChanges = 0
    private var lastID: String?
    private var lastY: CGFloat = 0
    private var lastIndex = 0

    /// One display frame. `personMoved`: a finger moved the list or it coasted since the last
    /// frame. `reader`: the row being read now (nil at the top of the list, where a new row shows
    /// at the top). `drawn`: where a row is drawn now (its top, in the list's visible frame) and
    /// its place in the list, nil when it is not on screen.
    mutating func frame(personMoved: Bool, reader: String?, drawn: (String) -> (y: CGFloat, index: Int)?) {
        if !personMoved, let lastID, let now = drawn(lastID) {
            samples += 1
            let shift = abs(now.y - lastY)
            maxShift = max(maxShift, shift)
            if shift > Self.shiftBar { shiftedFrames += 1 }
            if now.index != lastIndex { aboveChanges += 1 }
        }
        if let reader, let now = drawn(reader) {
            lastID = reader
            lastY = now.y
            lastIndex = now.index
        } else {
            lastID = nil
        }
    }

    /// The accessibility value a UI test reads.
    var summary: String {
        "samples=\(samples) shifted=\(shiftedFrames) maxShift=\((maxShift * 10).rounded() / 10) above=\(aboveChanges)"
    }
}
#endif

#if os(iOS) && DEBUG
import UIKit

/// `CMUX_MOBILE_LIST_READER_WATCH=1` (the list rig, `LIST_PASSES=0`): feeds `ListReaderWatch` from
/// the list on screen every display frame, and shows its counts as an invisible element
/// ("list.reader.watch", the counts as its label, every 10 frames) for a UI test. The rows are a diffable list's
/// (`String` item ids); a row's drawn top is its cell's presentation layer, so an animated move
/// counts in every frame it draws.
@MainActor
final class ListReaderWatchProbe: NSObject {
    private let find: () -> UIScrollView?
    private weak var list: UICollectionView?
    private var label: UILabel?
    private var link: CADisplayLink?
    private var watch = ListReaderWatch()
    private var lastTranslation: CGFloat = 0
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
        let translation = pan.translation(in: list).y
        let fingerMoved = (pan.state == .began || pan.state == .changed) && translation != lastTranslation
        lastTranslation = translation
        let personMoved = fingerMoved || list.isDecelerating
        let snapshot = source.snapshot()
        var starts: [String: Int] = [:]
        var running = 0
        for section in snapshot.sectionIdentifiers {
            starts[section] = running
            running += snapshot.numberOfItems(inSection: section)
        }
        let shown = (list.layer.presentation() ?? list.layer).bounds.minY
        watch.frame(personMoved: personMoved, reader: reader(list, source)) { id in
            guard let path = source.indexPath(for: id), let cell = list.cellForItem(at: path),
                  let section = source.sectionIdentifier(for: path.section) else { return nil }
            let top = (cell.layer.presentation() ?? cell.layer).frame.minY - shown
            return (top, (starts[section] ?? 0) + path.item)
        }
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
