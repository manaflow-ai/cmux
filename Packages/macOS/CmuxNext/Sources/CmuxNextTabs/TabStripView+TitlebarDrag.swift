public import AppKit
public import CmuxNextDesign

// Dogfood nxdog12/nxdog14: "tabs at top drag full window around". The strip
// answers the window's one titlebar decision (`TitlebarDragPolicy`): only
// empty strip space in the top row moves the window; a tab's pill, a chip and
// + never do. The gaps between them are empty space (#48653).
extension TabStripView: TitlebarPressDeciding {
    public func titlebarPress(atWindowPoint windowPoint: CGPoint) -> TitlebarPress {
        pressIsTitlebar(at: convert(windowPoint, from: nil)) ? .movesWindow : .staysPut
    }

    /// What a press at a strip point is for.
    public enum TitlebarHit: Equatable, Sendable {
        /// A tab's pill, a group chip, the + button or its chooser: the strip handles it and the window stays.
        case strip
        /// Any other strip space, the gaps between pills and buttons too: in the top row it moves the window and a
        /// double-click runs the titlebar action (https://github.com/manaflow-ai/cmux/issues/48653).
        case empty
    }

    /// What a press at `point` (strip coordinates) is for: the controls the strip's `mouseDown(with:)` acts on. While
    /// the strip is the top row's titlebar (`actsAsTitlebar`) a tab or chip is narrowed to its drawn pill (its slot
    /// ends in the gap before the next pill, `TabStripMetrics.pillFrame`), its close and audio buttons' slack kept;
    /// elsewhere the whole slot stays the tab's, so a lower strip's press and drag act as before.
    public func titlebarHit(at point: CGPoint) -> TitlebarHit {
        if isInNewTabButton(point) || isInNewTabMenuButton(point) || arrivingCloseTab(at: point) != nil { return .strip }
        let x = convert(point, to: tabsClip).x
        if let group = chipGroup(at: point) {
            guard actsAsTitlebar, let chip = groups.chips[group] else { return .strip }
            let pill = chip.pillFrame
            return x >= chip.frame.minX + pill.minX && x < chip.frame.minX + pill.maxX ? .strip : .empty
        }
        guard let id = tabID(at: point), let cell = cells[id] else { return .empty }
        guard actsAsTitlebar, !isInCloseButton(id, point), !isInAudioButton(id, point) else { return .strip }
        return x - cell.frame.minX < metrics.pillFrame(slotWidth: cell.frame.width, height: cell.frame.height).width ? .strip : .empty
    }

    /// Room past + and its chooser while the strip is the window's titlebar, on top of the end gap: a crowded top row
    /// still leaves the window a grab area after the chevron, 50 pt to the window's edge at Default (end gap included).
    /// A lower strip keeps only its end gap.
    /// Only the pane at the window's trailing edge keeps it (Leo 2026-12-04: a middle pane's room sat blank between + and its
    /// buttons, beside tabs already faded and cut); a middle pane's row still moves the window from its gaps.
    var titlebarTrailingRoom: CGFloat {
        guard actsAsTitlebar else { return 0 }
        return Self.keepsTitlebarTrailingRoom(paneMaxX: superview.map { $0.convert($0.bounds, to: nil).maxX },
                                              windowWidth: window?.contentView?.bounds.width) ? Metrics.scale(41).rounded() : 0
    }

    /// The pane ends at the window's trailing edge (or its place is not known yet).
    static func keepsTitlebarTrailingRoom(paneMaxX: CGFloat?, windowWidth: CGFloat?) -> Bool {
        guard let paneMaxX, let windowWidth else { return true }
        return paneMaxX >= windowWidth - 1
    }

    /// A press in `pane`'s tab row past this strip (its subview), in room the row keeps for buttons that do not show
    /// now. While the strip is the titlebar that room is empty strip space, so the press moves the window, as in
    /// Chromium. Option-drag drags the pane from the strip (PaneSwapDrag), so it never moves the window here.
    public func trailingRowPress(atWindowPoint windowPoint: CGPoint, in pane: NSView) -> TitlebarPress {
        guard !isHidden, actsAsTitlebar, NSApp.currentEvent?.modifierFlags.contains(.option) != true,
              let container = pane.superview else { return .staysPut }
        let point = pane.convert(windowPoint, from: nil)
        guard point.x >= frame.maxX, point.y >= frame.minY, point.y < frame.maxY,
              pane.hitTest(container.convert(windowPoint, from: nil)) === pane else { return .staysPut }
        return .movesWindow
    }

    /// Whether a press at `point` (strip coordinates) is the window's: empty strip space while the strip is the
    /// top row's titlebar. The strip leaves that press alone; the window moves or runs its double-click action.
    func pressIsTitlebar(at point: CGPoint) -> Bool {
        actsAsTitlebar && titlebarHit(at: point) == .empty
    }

    /// Strip-local rects of the controls that take the mouse, read from ``titlebarHit(at:)`` along the strip's middle
    /// line (one point apart), each the strip's full height: one source for both.
    func mouseRects() -> [CGRect] {
        var rects: [CGRect] = []
        var start: CGFloat?
        let y = bounds.midY
        for x in stride(from: bounds.minX, through: bounds.maxX, by: 1) {
            let control = x < bounds.maxX && titlebarHit(at: CGPoint(x: x, y: y)) == .strip
            if control, start == nil { start = x }
            if !control, let begin = start {
                rects.append(CGRect(x: begin, y: 0, width: x - begin, height: bounds.height))
                start = nil
            }
        }
        return rects
    }
}
