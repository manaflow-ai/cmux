// DEBUG only: the Settings scroll measure (SettingsScrollUITests).
#if os(iOS) && DEBUG
import SwiftUI
import UIKit

/// Measures a Settings list while it scrolls (`-cmux-mobile-settings-scroll-probe`): every display
/// frame it reads the list's visible rows, headers and footers, where each one sits in the list's
/// content, and the frame's interval. A row that moves in the content while it is on screen moved
/// for a reason other than the scroll (a row above it changed height, came or went). When the list
/// moved its offset with it (UIKit keeping what is on screen in place after a row above came in at
/// another height than its estimate), the row moved on screen as the scroll did: that is counted
/// apart, as `adjusted`. Otherwise the row jumped on screen: a vertical shift. The scroll's own
/// motion on screen in a frame is that of the rows that stayed where they were in the content, or,
/// when every row moved, the motion of the frame before. A frame
/// that comes more than half an interval late while the list moves is a hitch. It also counts how
/// often the Settings root's `body` ran.
///
/// The reading is the value of one accessibility element on the window, `settings.scroll.probe`,
/// read from UIKit at each query:
/// `frames=… scrolling=… hitches=… hitchMs=… scrollMs=… worstMs=… shifts=… maxShift=… adjusted=… resizes=… bodies=… | notes`.
/// The counts only grow: a test reads them before and after a gesture and compares. Each note (a row
/// that moved or resized) is stamped with the wall clock (`@<epoch seconds>`), so it lines up with a
/// screen recording.
@MainActor
enum SettingsScrollProbe {
    static let isEnabled = CommandLine.arguments.contains("-cmux-mobile-settings-scroll-probe")
    /// How often a Settings root's `body` ran since launch.
    private(set) static var bodies = 0

    static func noteBody() {
        guard isEnabled else { return }
        bodies += 1
    }

    /// Put on a Settings list (its background): installs the window's probe and follows that list.
    struct Attach: View {
        var body: some View {
            if SettingsScrollProbe.isEnabled {
                Installer().frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }

    private struct Installer: UIViewRepresentable {
        func makeUIView(context: Context) -> InstallerView { InstallerView() }
        func updateUIView(_ view: InstallerView, context: Context) {}
    }

    final class InstallerView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach(tries: 20)
        }

        /// The list may join the window after this view (the root's first build): look again a few times.
        private func attach(tries: Int) {
            guard let window else { return }
            let probe = window.subviews.compactMap { $0 as? ProbeView }.first ?? {
                let probe = ProbeView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
                window.addSubview(probe)
                return probe
            }()
            // The list beside this view (a List's background sits next to its collection view).
            var ancestor: UIView? = superview
            for _ in 0..<10 {
                guard let current = ancestor else { break }
                if let list = Self.firstList(in: current, depth: 10) {
                    probe.follow(list)
                    return
                }
                ancestor = current.superview
            }
            guard tries > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.attach(tries: tries - 1) }
        }

        private static func firstList(in view: UIView, depth: Int) -> UICollectionView? {
            if let list = view as? UICollectionView { return list }
            guard depth > 0 else { return nil }
            for child in view.subviews {
                if let list = firstList(in: child, depth: depth - 1) { return list }
            }
            return nil
        }
    }

    final class ProbeView: UIView {
        private var lists: [Weak] = []
        private struct Weak { weak var list: UICollectionView? }
        /// The list on screen: the last one followed that is still in a window (a pushed page's, else the root's).
        private var list: UICollectionView? { lists.last(where: { $0.list?.window != nil })?.list }
        private weak var measured: UICollectionView?
        private var link: CADisplayLink?
        private var lastTime: CFTimeInterval?
        private var lastPlaces: [String: CGRect] = [:]
        private var lastOffset: CGFloat = 0
        private var frames = 0
        private var scrollingFrames = 0
        private var hitches = 0
        private var hitchMs: Double = 0
        private var scrollMs: Double = 0
        private var worstMs: Double = 0
        private var shifts = 0
        /// How far the scroll moved rows on screen in the frame before.
        private var lastScreenStep: CGFloat = 0
        private var adjusted = 0
        private var maxShift: CGFloat = 0
        private var resizes = 0
        private var notes: [String] = []

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            accessibilityIdentifier = "settings.scroll.probe"
            accessibilityLabel = "Settings scroll probe"
            accessibilityTraits = .staticText
        }

        required init?(coder: NSCoder) { nil }

        override var accessibilityValue: String? {
            get { reading }
            set {}
        }

        func follow(_ list: UICollectionView) {
            lists.removeAll { $0.list == nil || $0.list === list }
            lists.append(Weak(list: list))
            if link == nil {
                let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
                link.add(to: .main, forMode: .common)
                self.link = link
            }
        }

        private var reading: String {
            let head = String(format: "frames=%d scrolling=%d hitches=%d hitchMs=%.1f scrollMs=%.0f worstMs=%.1f shifts=%d maxShift=%.1f adjusted=%d resizes=%d bodies=%d",
                              frames, scrollingFrames, hitches, hitchMs, scrollMs, worstMs, shifts, maxShift, adjusted, resizes, SettingsScrollProbe.bodies)
            return notes.isEmpty ? head : head + " | " + notes.suffix(12).joined(separator: "; ")
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard let list else {
                lastTime = nil
                lastPlaces = [:]
                return
            }
            if measured !== list {
                // Another page's list: nothing it showed compares with this one's.
                measured = list
                lastPlaces = [:]
                lastTime = nil
                lastOffset = list.contentOffset.y
            }
            frames += 1
            let moving = list.isTracking || list.isDragging || list.isDecelerating
                || abs(list.contentOffset.y - lastOffset) > 0.01
            let offsetStep = list.contentOffset.y - lastOffset
            lastOffset = list.contentOffset.y
            let expected = link.targetTimestamp - link.timestamp
            if let lastTime, moving, expected > 0 {
                let interval = link.timestamp - lastTime
                if interval > 0, interval < 1 {
                    scrollingFrames += 1
                    scrollMs += interval * 1000
                    worstMs = max(worstMs, interval * 1000)
                    if interval > 1.5 * expected {
                        hitches += 1
                        hitchMs += (interval - expected) * 1000
                    }
                }
            }
            lastTime = link.timestamp
            // Where each visible row, header and footer sits in the content, by its index path.
            var places: [String: CGRect] = [:]
            for cell in list.visibleCells {
                if let path = list.indexPath(for: cell) { places["r\(path.section).\(path.item)"] = cell.frame }
            }
            for kind in [UICollectionView.elementKindSectionHeader, UICollectionView.elementKindSectionFooter] {
                for path in list.indexPathsForVisibleSupplementaryElements(ofKind: kind) {
                    if let view = list.supplementaryView(forElementKind: kind, at: path) {
                        places["\(kind == UICollectionView.elementKindSectionHeader ? "h" : "f")\(path.section)"] = view.frame
                    }
                }
            }
            let visible = list.bounds
            // Wall-clock seconds: a recording of the screen started at a known epoch lines up with them.
            let t = Date().timeIntervalSince1970
            let seen = places.compactMap { key, frame -> (key: String, frame: CGRect, last: CGRect)? in
                guard let last = lastPlaces[key], visible.intersects(frame), visible.intersects(last) else { return nil }
                return (key, frame, last)
            }
            // The scroll's motion on screen this frame: the rows that stayed put in the content
            // moved on screen by the offset alone; with none, the motion goes on as it was.
            let screenStep = seen.contains { abs($0.frame.minY - $0.last.minY) <= 0.5 } ? -offsetStep : lastScreenStep
            lastScreenStep = screenStep
            for (key, frame, last) in seen {
                let moved = frame.minY - last.minY
                if abs(moved) > 0.5 {
                    // How far it went on screen beyond the scroll's own motion.
                    let jump = (moved - offsetStep) - screenStep
                    if abs(jump) <= 2 {
                        adjusted += 1
                        continue
                    }
                    shifts += 1
                    maxShift = max(maxShift, abs(jump))
                    notes.append(String(format: "@%.3f %@ moved %.1f, on screen %.1f (y %.0f, h %.0f->%.0f)", t, key, moved, jump, frame.minY, last.height, frame.height))
                } else if abs(frame.height - last.height) > 0.5 {
                    resizes += 1
                    notes.append(String(format: "@%.3f %@ resized %.0f->%.0f", t, key, last.height, frame.height))
                }
            }
            if notes.count > 64 { notes.removeFirst(notes.count - 64) }
            lastPlaces = places
        }
    }
}
#endif
