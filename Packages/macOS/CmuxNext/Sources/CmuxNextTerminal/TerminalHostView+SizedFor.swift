public import AppKit
import CmuxNextDesign

/// The dimensions chip and the hatch beside a grid another view sets (plans/cmux-next/sync-ux/DESIGN.md 2.6).
extension TerminalHostView {
    /// The dimensions chip's long text (its tooltip, "Sized for Maya's iPhone · 54×44"), nil while
    /// hidden (diagnostics and tests).
    var sizedForText: String? {
        sizedForChip?.shown.map { TerminalSizedForChip.text(for: $0) }
    }

    /// What the dimensions chip reads ("54×44"), nil while hidden (diagnostics and tests).
    public var sizedForDimensions: String? {
        sizedForChip?.shown.map { TerminalSizedForChip.dimensions($0) }
    }

    /// Where Connected Devices opens from: the dimensions chip while it shows, else nil (the App
    /// anchors at the pane's top-trailing corner).
    public var connectedDevicesAnchor: NSView? {
        guard let sizedForChip, !sizedForChip.isHidden else { return nil }
        return sizedForChip
    }

    /// The chip's click, as a press with the pointer would run it (tests and the debug socket).
    func pressSizedForChip() {
        _ = sizedForChip?.accessibilityPerformPress()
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

    func layoutSizeHatch() {
        let grid = sizedForGridRect
        if grid == nil, sizeHatch == nil { return }
        if sizeHatch == nil {
            let hatch = TerminalSizeHatchView()
            sizeHatch = hatch
            addChrome(hatch, .hatch)
        }
        guard let sizeHatch else { return }
        let area = CGRect(x: terminalBounds.minX, y: terminalBounds.minY,
                          width: max(0, terminalBounds.width - scrollerWidth), height: terminalBounds.height)
        if sizeHatch.frame != area { sizeHatch.frame = area }
        sizeHatch.ground = hatchGround
        sizeHatch.show(grid: grid.map { $0.offsetBy(dx: -area.minX, dy: -area.minY) })
    }

    func showSizedFor(_ sizedFor: TerminalSizedFor?) {
        guard sizedFor != sizedForChip?.shown else { return }
        if sizedForChip == nil {
            let chip = TerminalSizedForChip()
            chip.onOpen = { [weak self] in self?.onOpenConnectedDevices?() }
            sizedForChip = chip
            addChrome(chip, .overlay)
        }
        sizedForChip?.show(sizedFor)
        needsLayout = true
    }
}
