#if os(iOS)
import CmuxMetalList
import CmuxMetalListCore
import CmuxSpinner
import UIKit

/// What moves on a still Metal list, turned by Core Animation as the old rows' own views turn it: a working row's
/// spinner (`CmuxSpinner(role: .thinking)` at `.mini`, a `CmuxSpinnerView` of 10 points) and its "is working" line's
/// shimmer (`ShimmerText`'s `ShimmerHighlightView`), each placed over the drawing where the row asks for it as each
/// frame draws. Drawn by the list, the dots and the shimmer kept its frame loop running while a working row showed: a
/// main-thread frame on every display tick, where the old list's cost the main thread nothing.
@MainActor
final class WorkspacesMetalAnimations {
    /// Over the drawing and under the list's scroll view (its hosted views, a swiped row, the rename field).
    let overlay = UIView()
    private var spinners: [String: CmuxSpinnerView] = [:]
    private var spareSpinners: [CmuxSpinnerView] = []
    private var shimmers: [String: ShimmerHighlightView] = [:]
    private var spareShimmers: [ShimmerHighlightView] = []

    static let side: CGFloat = 10

    init() {
        overlay.isUserInteractionEnabled = false
        overlay.accessibilityElementsHidden = true
        overlay.clipsToBounds = true
    }

    /// The spinners and shimmers showing now, by row (tests).
    var shownSpinners: [String: CGRect] { spinners.mapValues(\.frame) }
    var shownShimmers: [String: CGRect] { shimmers.mapValues(\.frame) }

    func install(in list: MetalListView) {
        overlay.frame = list.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        list.insertSubview(overlay, belowSubview: list.scrollView)
    }

    /// Where `display` asks for a spinner (`WorkspacesMetalPresenter.spinnerTag`), in row points; nil: none.
    static func mark(in display: ListRowDisplay) -> CGRect? {
        display.items.first { $0.tag == WorkspacesMetalPresenter.spinnerTag }?.frame
    }

    static func makeSpinner() -> CmuxSpinnerView {
        let view = CmuxSpinnerView(side: side, role: .thinking)
        view.isAccessibilityElement = false
        view.startAnimating()
        return view
    }

    /// Each working row's spinner and shimmer where `frame` drew the row: its motion, fade and a lift's scale. A row
    /// gone from the frame, or no longer working, gives them back. `lineFont`: line 2's font at the list's size.
    func place(_ frame: ListFrame, lineFont: UIFont) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var spun: Set<String> = []
        var swept: Set<String> = []
        for row in frame.rows {
            if let mark = Self.mark(in: row.display), !spun.contains(row.id) {
                let view = spinners[row.id] ?? takeSpinner()
                spinners[row.id] = view
                view.frame = Self.box(mark, in: row)
                view.alpha = row.opacity * (row.overrides[WorkspacesMetalPresenter.spinnerTag]?.opacity ?? 1)
                spun.insert(row.id)
            }
            if !frame.reducedMotion, let line = row.display.textFrames[WorkspacesMetalPresenter.shimmerName],
               !swept.contains(row.id), case let .row(model)? = row.row?.content(as: WorkspacesMetalContent.self)?.body,
               let text = model.lineRest {
                let view = shimmers[row.id] ?? takeShimmer()
                shimmers[row.id] = view
                let lines = max(1, Int((line.height / lineFont.lineHeight).rounded()))
                view.configure(text: text, font: lineFont, lines: lines)
                // Bounds kept through a lift's scale (a new size starts the sweep again).
                let placed = Self.box(line, in: row)
                view.bounds = CGRect(origin: .zero, size: line.size)
                view.center = CGPoint(x: placed.midX, y: placed.midY)
                view.transform = row.scale == 1 ? .identity : CGAffineTransform(scaleX: row.scale, y: row.scale)
                view.alpha = row.opacity * CGFloat(model.lineOpacity)
                swept.insert(row.id)
            }
        }
        for (id, view) in spinners where !spun.contains(id) {
            view.isHidden = true
            spinners[id] = nil
            spareSpinners.append(view)
        }
        for (id, view) in shimmers where !swept.contains(id) {
            view.isHidden = true
            shimmers[id] = nil
            spareShimmers.append(view)
        }
    }

    /// `rect` (row points) where `row` is drawn: its origin, and its scale about its centre.
    private static func box(_ rect: CGRect, in row: ListVisibleRow) -> CGRect {
        let frame = row.frame
        let centre = CGPoint(x: frame.midX + (row.origin.x + rect.midX - frame.midX) * row.scale,
                             y: frame.midY + (row.origin.y + rect.midY - frame.midY) * row.scale)
        let size = CGSize(width: rect.width * row.scale, height: rect.height * row.scale)
        return CGRect(x: centre.x - size.width / 2, y: centre.y - size.height / 2, width: size.width, height: size.height)
    }

    private func takeSpinner() -> CmuxSpinnerView {
        if let view = spareSpinners.popLast() {
            view.isHidden = false
            return view
        }
        let view = Self.makeSpinner()
        overlay.addSubview(view)
        return view
    }

    private func takeShimmer() -> ShimmerHighlightView {
        if let view = spareShimmers.popLast() {
            view.isHidden = false
            return view
        }
        let view = ShimmerHighlightView()
        overlay.addSubview(view)
        return view
    }
}
#endif
