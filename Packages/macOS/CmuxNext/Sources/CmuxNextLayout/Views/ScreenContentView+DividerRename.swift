import AppKit

extension ScreenContentView {
    /// A divider whose column, row or split changed id in place (the daemon's echo of a New Column's or New Row's
    /// stand-in) is the same view: the departed kind of the same case whose frame goes to the same rect takes the new
    /// kind. Its frame's spring goes on, and so do the moves of a motion on its layer (`PaneCommitMotion.lines`): a new
    /// view would show at its rest place while the panes beside it still move.
    func renameDividers(to targets: [DividerHandleView.Kind: (rect: CGRect, axis: SplitAxis)]) {
        var departed = dividerViews.keys.filter { targets[$0] == nil }
        guard !departed.isEmpty else { return }
        for (kind, target) in targets where dividerViews[kind] == nil {
            guard let index = departed.firstIndex(where: { old in
                Self.sameCase(old, kind) && dividerFrames[old].map { Self.sameRect($0.targetRect, target.rect) } == true
            }) else { continue }
            let old = departed.remove(at: index)
            guard let view = dividerViews.removeValue(forKey: old) else { continue }
            // A drag of the old kind ends, as when its view goes.
            if activeDrag?.kind == old { endDrag() }
            view.rename(to: kind)
            wire(view)
            dividerViews[kind] = view
            dividerFrames[kind] = dividerFrames.removeValue(forKey: old)
        }
    }

    /// The drag and the menu of `view`'s kind.
    func wire(_ view: DividerHandleView) {
        let kind = view.kind
        view.onDrag = { [weak self] event in self?.handleDrag(kind: kind, event: event) }
        guard case let .split(split) = kind else { return }
        view.contextMenu = { [weak self] in self?.context.dividerMenu?(split) }
        view.isLineHidden = hiddenDividers.contains(split)
    }

    private static func sameCase(_ a: DividerHandleView.Kind, _ b: DividerHandleView.Kind) -> Bool {
        switch (a, b) {
        case (.split, .split), (.columnEdge, .columnEdge), (.rowEdge, .rowEdge): true
        default: false
        }
    }

    private static func sameRect(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5 && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }
}
