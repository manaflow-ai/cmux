public import AppKit
public import CmuxNextDesign

// The flush corner (`chrome.cornerFlush`, Thunderdome r2 A): the selected tab is the content card's
// color and runs down to the strip's bottom, into the card, and the window root learns when the
// selected tab is the strip's first, so the card's corner under it goes square.
extension TabStripView: TabStripCorner {
    public var cornerFrameInWindow: CGRect { convert(bounds, to: nil) }

    public var selectsLeadingTab: Bool { leadsWithSelection }

    public func setRunsIntoCard(_ runs: Bool) {
        guard runs != runsIntoCard else { return }
        runsIntoCard = runs
        needsLayout = true
    }

    public func setTonedInCard(_ toned: Bool) {
        // Unchanged: the chrome redrew (a new shade or contrast), so the tone follows.
        guard toned != tonedInCard else {
            if toned { updateInCardTone() }
            return
        }
        tonedInCard = toned
        needsLayout = true
        if !toned { updateInCardTone() }
    }

    /// Gives every cell the foot below its pill (the selected one draws it), reports whether the selected tab is first.
    func updateCornerFlush(tabY: CGFloat, tabHeight: CGFloat) {
        // Bottom tabs have no card under them (`CornerFlushChrome.apply`): the selected tab stays a pill.
        // A strip inside the card (a lower split pane's) runs into its pane's content too while the top row's
        // tabs are folders (``setTonedInCard(_:)``), on its own toned row, so every selected tab joins the content.
        // `appearance.tabShape` rounded keeps every selected tab a capsule on its row, never a folder.
        let runsDown = isPaneTabRow && (runsIntoCard || tonedInCard) && CornerFlush.current.isOn
            && DesignSettings.shared.tabBarPosition != .bottom && DesignSettings.shared.tabShape.runsIntoCard
        let foot = runsDown ? max(0, bounds.height - (tabY + tabHeight)) : 0
        for cell in cells.values { cell.cornerFoot = foot }
        rowPillBottom = tabY + tabHeight
        reportCornerLead()
    }

    /// A strip inside the card, toned (``tonedInCard``): the frame's shade over its row and the tab row's divider at
    /// its bottom, both less the selected folder tab, as the window's chrome draws them for the top row
    /// (`MainPaneChromeShadeView`), so a lower pane's selected tab reads as the top row's does. Leo, 2026-11-12:
    /// "fixing up the whole, like, polish of the two-tone mode". O(1): only the selected tab is read.
    func updateInCardTone() {
        // The gooey tabs (`TabStripGoo`) draw the row's shade and divider themselves, around their moving blob.
        updateRowBacking()
        guard !TabStripGoo.drive(self), tonedInCard || rowBacked, let host = layer else {
            inCardTone?.shade.path = nil
            inCardTone?.divider.path = nil
            inCardToneDrawn = nil
            return
        }
        let tone: (shade: CAShapeLayer, divider: CAShapeLayer)
        if let made = inCardTone {
            tone = made
        } else {
            tone = (CAShapeLayer(), CAShapeLayer())
            for part in [tone.shade, tone.divider] {
                part.actions = ["path": NSNull(), "fillColor": NSNull(), "position": NSNull(), "bounds": NSNull()]
                host.insertSublayer(part, at: 0)
            }
            inCardTone = tone
        }
        let folder = folderPath(in: tone.shade)
        let tokens = themeScope.tokens
        let alpha = Metrics.mainPaneChromeShade(isDark: tokens.isDark, tokens: tokens), strength = Metrics.tabRowDividerStrength
        let ink = themeScope.perform { Palette.chromeDivider }
        let frame = Metrics.chromeFrameInk(tokens)
        // Each chrome redraw redraws every strip (`markTopRow`): an unchanged one stops here, O(strips) not O(strips²).
        // The divider's weight and place as the top row's: a hairline just inside the strip's bottom (flipped: maxY).
        // The weight follows `appearance.borders` (`Borders.width`), so a change of it redraws.
        let weight = Metrics.lineWidth(Metrics.dividerThickness)
        // No divider over a toolbar that meets the tabs (``meetsToolbar``): the tabs and the omnibar are one surface.
        let lined = strength > 0 && !meetsToolbar
        let key = InCardToneKey(bounds: bounds, folder: folder?.boundingBoxOfPath, alpha: alpha, strength: strength,
                                ink: ink, frame: frame, weight: weight, lined: lined)
        guard key != inCardToneDrawn else { return }
        inCardToneDrawn = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        tone.shade.frame = bounds
        tone.divider.frame = bounds
        var shade = CGPath(rect: bounds, transform: nil)
        var line = CGPath(rect: CGRect(x: 0, y: bounds.maxY - weight, width: bounds.width, height: weight), transform: nil)
        if let folder {
            shade = shade.subtracting(folder)
            line = line.subtracting(folder)
        }
        tone.shade.path = shade
        tone.shade.fillColor = frame.withAlphaComponent(alpha).cgColor
        tone.divider.path = lined ? line : nil
        tone.divider.fillColor = ink.withAlphaComponent(ink.alphaComponent * strength).cgColor
    }

    /// Reports to the window root whether the selected tab is the strip's first, on its leading edge,
    /// so the card's corner under it squares or rounds in the same pass as the tab's fill. O(1): only
    /// the selected tab is read, so a selection change costs the same at any tab count.
    func reportCornerLead() {
        guard isPaneTabRow else { return }
        // First, so a row that starts or stops being backed reports its band (``selectedFolderPath(in:)``) now.
        updateRowBacking()
        // A toned strip inside the card moves its row's hole with the selection too.
        defer { updateInCardTone() }
        let on = CornerFlush.current.isOn
        var leads = false
        if on, tabsClip.frame.minX <= 0.5, let id = model.selectedID, let cell = cells[id], let place = placed[id] {
            let frame = cellFrame(place, isPinned: cell.item.isPinned)
            leads = frame.minX <= 0.5 && frame.maxX > 0.5
        }
        if let id = model.selectedID { cells[id]?.cornerFeetSkipsLeading = leads }
        // While it leads, every layout reports too: the strip may have reached the card's corner since. A
        // strip that moved in the window reports its new place (the chrome checks the tab row is whole).
        let frame = on ? cornerFrameInWindow : nil
        let folder = on ? layer.flatMap { selectedFolderPath(in: $0)?.boundingBoxOfPath } : nil
        guard leads != leadsWithSelection || leads || (on && !reportedCornerFlush) || frame != reportedCornerFrame
            || folder != reportedFolderFrame else { return }
        leadsWithSelection = leads
        reportedCornerFrame = frame
        reportedFolderFrame = folder
        // Not yet in a window root's tree: report again on the next layout.
        reportedCornerFlush = CornerFlushChrome.stripDidChange(self) && on
    }

    /// The selected tab's folder in `target`'s coordinates, clipped to the tabs' visible run (`TabStripCorner`).
    /// Under the gooey tabs, the whole row: the strip shades it itself, less the blob.
    /// A backed row (``rowBacked``), the whole row too: the strip shades it itself over its backing.
    public func selectedFolderPath(in target: CALayer) -> CGPath? {
        if let band = TabStripGoo.band(of: self, in: target) { return band }
        if rowBacked, let host = layer { return Self.map(CGPath(rect: bounds, transform: nil), from: host, to: target) }
        return folderPath(in: target)
    }

    /// The selected tab's own folder in `target`'s coordinates, clipped to the tabs' visible run.
    func folderPath(in target: CALayer) -> CGPath? {
        guard isPaneTabRow, let id = model.selectedID, let cell = cells[id], let path = cell.folderPath(),
              let clip = tabsClip.layer else { return nil }
        let visible = Self.map(path, from: cell.layer, to: clip).intersection(CGPath(rect: clip.bounds, transform: nil))
        guard !visible.isEmpty else { return nil }
        return Self.map(visible, from: clip, to: target)
    }

    /// `path`, in `source`'s coordinates, in `target`'s (one layer tree): the affine map the layers'
    /// geometry gives, a flip between flipped and unflipped views included.
    static func map(_ path: CGPath, from source: CALayer, to target: CALayer) -> CGPath {
        let o = target.convert(CGPoint.zero, from: source)
        let x = target.convert(CGPoint(x: 1, y: 0), from: source)
        let y = target.convert(CGPoint(x: 0, y: 1), from: source)
        var transform = CGAffineTransform(a: x.x - o.x, b: x.y - o.y, c: y.x - o.x, d: y.y - o.y, tx: o.x, ty: o.y)
        return path.copy(using: &transform) ?? path
    }
}

/// What a strip's in-card tone was drawn from (``TabStripView/updateInCardTone()``).
struct InCardToneKey: Equatable {
    var bounds: CGRect
    var folder: CGRect?
    var alpha: CGFloat
    var strength: CGFloat
    var ink: NSColor
    /// The frame's wash color (`Metrics.chromeFrameInk`): a theme change under Subtle Tone repaints the row.
    var frame: NSColor
    var weight: CGFloat
    var lined: Bool
}
