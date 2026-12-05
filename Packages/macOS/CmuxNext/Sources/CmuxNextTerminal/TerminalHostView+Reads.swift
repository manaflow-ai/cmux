import AppKit

/// What the host's chrome shows, for diagnostics and tests, and the grid rect the "Sized for" hatch stops at.
extension TerminalHostView {
    /// The restart button's title while shown ("Restart Shell Here" or
    /// "Recover"), nil while hidden (diagnostics and tests).
    var restartButtonTitle: String? {
        guard let restartButton, !restartButton.isHidden else { return nil }
        return restartButton.shownTitle
    }

    /// The no-free-PTY notice's words while shown, nil while hidden (diagnostics and tests).
    var noFreePtyText: String? { noFreePty.shownText }

    /// The "Sized for" chip's text, nil while hidden (diagnostics and tests).
    var sizedForText: String? {
        sizedForChip?.shown.map { TerminalSizedForChip.text(for: $0) }
    }

    /// The grid's rect in this view while another view sets it smaller than the terminal's area
    /// (y up), nil otherwise: where the hatch stops.
    var sizedForGridRect: CGRect? {
        guard let shown = sizedForChip?.shown, let model = current?.session?.model,
              model.cellPixelSize.width > 0, model.cellPixelSize.height > 0 else { return nil }
        let scale = window?.backingScaleFactor ?? 2
        let size = CGSize(width: CGFloat(shown.grid.columns) * model.cellPixelSize.width / scale,
                          height: CGFloat(shown.grid.rows) * model.cellPixelSize.height / scale)
        let area = CGRect(x: terminalBounds.minX, y: terminalBounds.minY,
                          width: max(0, terminalBounds.width - scrollerWidth), height: terminalBounds.height)
        let origin = firstCellOrigin
        let grid = CGRect(x: area.minX + origin.x, y: area.maxY - origin.y - size.height, width: size.width, height: size.height)
        // Hatch only where the grid leaves room: a cropped grid fills the area.
        guard grid.maxX < area.maxX - 1 || grid.minY > area.minY + 1 else { return nil }
        return grid.intersection(area)
    }
}
