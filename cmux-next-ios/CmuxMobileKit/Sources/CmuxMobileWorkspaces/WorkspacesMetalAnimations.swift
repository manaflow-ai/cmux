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
    /// The lifted row's own spinner and shimmer, over `overlay`: a lifted row covers the other rows' (`liftMask`).
    let liftedOverlay = UIView()
    /// While a row is lifted, `overlay`'s mask: whole but for the lifted row's shape, where only what shows through
    /// the lifted row shows (`1 - opacity`), as the UIKit list's drag preview covers the cells' spinners and shimmers
    /// under it. Over the drawing, the other rows' shimmers swept across the lifted row (into-group at 08fbbd85).
    let liftMask = CALayer()
    private let maskAround = CAShapeLayer()
    private let maskUnder = CAShapeLayer()
    private var spinners: [String: CmuxSpinnerView] = [:]
    private var spareSpinners: [CmuxSpinnerView] = []
    private var shimmers: [String: ShimmerHighlightView] = [:]
    private var spareShimmers: [ShimmerHighlightView] = []

    static let side: CGFloat = 10

    init() {
        overlay.isUserInteractionEnabled = false
        overlay.accessibilityElementsHidden = true
        overlay.clipsToBounds = true
        liftedOverlay.isUserInteractionEnabled = false
        liftedOverlay.accessibilityElementsHidden = true
        liftedOverlay.clipsToBounds = true
        maskAround.fillRule = .evenOdd
        for layer in [maskAround, maskUnder] {
            layer.fillColor = UIColor.black.cgColor
            liftMask.addSublayer(layer)
        }
    }

    /// The spinners and shimmers showing now, by row (tests).
    var shownSpinners: [String: CGRect] { spinners.mapValues(\.frame) }
    var shownShimmers: [String: CGRect] { shimmers.mapValues(\.frame) }

    func install(in list: MetalListView) {
        overlay.frame = list.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        list.insertSubview(overlay, belowSubview: list.scrollView)
        liftedOverlay.frame = list.bounds
        liftedOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        list.insertSubview(liftedOverlay, aboveSubview: overlay)
    }

    /// The lifted row's shape as `frame` draws it (its scale, its corners), in list points; nil: no row is lifted.
    static func liftedShape(_ frame: ListFrame) -> (rect: CGRect, radius: CGFloat, opacity: CGFloat)? {
        guard let row = frame.rows.first(where: \.isLifted) else { return nil }
        return (box(CGRect(origin: .zero, size: row.frame.size), in: row), WorkspacesMetalPresenter.liftCorner * row.scale,
                row.opacity)
    }

    private func coverLifted(_ frame: ListFrame) {
        guard let (rect, radius, opacity) = Self.liftedShape(frame) else {
            overlay.layer.mask = nil
            return
        }
        let bounds = overlay.bounds
        let card = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        let around = UIBezierPath(rect: bounds)
        around.append(card)
        liftMask.frame = bounds
        maskAround.frame = bounds
        maskUnder.frame = bounds
        maskAround.path = around.cgPath
        maskUnder.path = card.cgPath
        maskUnder.opacity = Float(max(0, 1 - opacity))
        if overlay.layer.mask !== liftMask { overlay.layer.mask = liftMask }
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
        coverLifted(frame)
        var spun: Set<String> = []
        var swept: Set<String> = []
        for row in frame.rows {
            if let mark = Self.mark(in: row.display), !spun.contains(row.id) {
                let view = spinners[row.id] ?? takeSpinner()
                spinners[row.id] = view
                host(view, lifted: row.isLifted)
                view.frame = Self.box(mark, in: row)
                view.alpha = row.opacity * (row.overrides[WorkspacesMetalPresenter.spinnerTag]?.opacity ?? 1)
                spun.insert(row.id)
            }
            if !frame.reducedMotion, let line = row.display.textFrames[WorkspacesMetalPresenter.shimmerName],
               !swept.contains(row.id), case let .row(model)? = row.row?.content(as: WorkspacesMetalContent.self)?.body,
               let text = model.lineRest {
                let view = shimmers[row.id] ?? takeShimmer()
                shimmers[row.id] = view
                host(view, lifted: row.isLifted)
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
        #if DEBUG
        WorkspacesMetalDragHoldProbe.shared.placed(shimmers: Array(shimmers.values), spinners: spinners.count)
        #endif
    }

    /// A working row's spinner and shimmer for its menu preview, in the row's own points: new views, turning on their
    /// own, as the UIKit list's preview (the live cell) shows its row's. The drawn row lacked them (rename clip at
    /// 08fbbd85: the UIKit preview's dots and sweep, none on the Metal one).
    static func previewViews(for row: ListVisibleRow, lineFont: UIFont, reducedMotion: Bool) -> [UIView] {
        var views: [UIView] = []
        if let mark = mark(in: row.display) {
            let view = makeSpinner()
            view.frame = mark
            view.alpha = row.overrides[WorkspacesMetalPresenter.spinnerTag]?.opacity ?? 1
            views.append(view)
        }
        if !reducedMotion, let line = row.display.textFrames[WorkspacesMetalPresenter.shimmerName],
           case let .row(model)? = row.row?.content(as: WorkspacesMetalContent.self)?.body, let text = model.lineRest {
            let view = ShimmerHighlightView()
            view.configure(text: text, font: lineFont, lines: max(1, Int((line.height / lineFont.lineHeight).rounded())))
            view.frame = line
            view.alpha = CGFloat(model.lineOpacity)
            views.append(view)
        }
        return views
    }

    /// `rect` (row points) where `row` is drawn: its origin, and its scale about its centre.
    private static func box(_ rect: CGRect, in row: ListVisibleRow) -> CGRect {
        let frame = row.frame
        let centre = CGPoint(x: frame.midX + (row.origin.x + rect.midX - frame.midX) * row.scale,
                             y: frame.midY + (row.origin.y + rect.midY - frame.midY) * row.scale)
        let size = CGSize(width: rect.width * row.scale, height: rect.height * row.scale)
        return CGRect(x: centre.x - size.width / 2, y: centre.y - size.height / 2, width: size.width, height: size.height)
    }

    /// A lifted row's views go over the mask with it; every other row's under it.
    private func host(_ view: UIView, lifted: Bool) {
        let host = lifted ? liftedOverlay : overlay
        if view.superview !== host { host.addSubview(view) }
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
