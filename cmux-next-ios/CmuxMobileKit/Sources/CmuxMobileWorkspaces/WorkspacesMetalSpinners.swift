#if os(iOS)
import CmuxMetalList
import CmuxMetalListCore
import CmuxSpinner
import UIKit

/// The working rows' spinners over the Metal list: the old row's own spinner (`CmuxSpinner(role: .thinking)` at
/// `.mini`, a `CmuxSpinnerView` of 10 points), turned by Core Animation and placed at each working row's mark as
/// each frame draws. Drawn by the list, the dots kept its frame loop running while any working row showed: a
/// main-thread frame on every display tick, where the old list's spinners cost the main thread nothing.
@MainActor
final class WorkspacesMetalSpinners {
    /// Over the drawing and under the list's scroll view (its hosted views, a swiped row, the rename field).
    let overlay = UIView()
    private var views: [String: CmuxSpinnerView] = [:]
    private var spare: [CmuxSpinnerView] = []

    static let side: CGFloat = 10

    init() {
        overlay.isUserInteractionEnabled = false
        overlay.accessibilityElementsHidden = true
        overlay.clipsToBounds = true
    }

    /// The spinners showing now (tests).
    var shown: [String: CGRect] {
        views.compactMapValues { $0.isHidden ? nil : $0.frame }
    }

    func install(in list: MetalListView) {
        overlay.frame = list.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        list.insertSubview(overlay, belowSubview: list.scrollView)
    }

    /// Where `display` asks for a spinner (`WorkspacesMetalPresenter.spinnerTag`), in row points; nil: none.
    static func mark(in display: ListRowDisplay) -> CGRect? {
        display.items.first { $0.tag == WorkspacesMetalPresenter.spinnerTag }?.frame
    }

    static func makeView() -> CmuxSpinnerView {
        let view = CmuxSpinnerView(side: side, role: .thinking)
        view.isAccessibilityElement = false
        view.startAnimating()
        return view
    }

    /// Each working row's spinner at its mark as `frame` drew the row: its motion, fade and a lift's scale. A row
    /// gone from the frame, or no longer working, gives its spinner back.
    func place(_ frame: ListFrame) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var placed: Set<String> = []
        for row in frame.rows {
            guard let mark = Self.mark(in: row.display), !placed.contains(row.id) else { continue }
            let box = row.frame
            let centre = CGPoint(x: box.midX + (row.origin.x + mark.midX - box.midX) * row.scale,
                                 y: box.midY + (row.origin.y + mark.midY - box.midY) * row.scale)
            let side = Self.side * row.scale
            let view = views[row.id] ?? take()
            views[row.id] = view
            view.frame = CGRect(x: centre.x - side / 2, y: centre.y - side / 2, width: side, height: side)
            view.alpha = row.opacity * (row.overrides[WorkspacesMetalPresenter.spinnerTag]?.opacity ?? 1)
            view.isHidden = false
            placed.insert(row.id)
        }
        for (id, view) in views where !placed.contains(id) {
            view.isHidden = true
            views[id] = nil
            spare.append(view)
        }
    }

    private func take() -> CmuxSpinnerView {
        if let view = spare.popLast() { return view }
        let view = Self.makeView()
        overlay.addSubview(view)
        return view
    }
}
#endif
