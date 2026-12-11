import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The pin a workspace row leads with while its workspace is pinned inside its group: the pin a pinned workspace's row
/// draws in the Pinned band (`SidebarItemRowView`'s leading pin), by that row's rules, so a pinned row reads the same
/// inside a group and outside one. The same glyph in Home's glyph square (`SidebarStyle.pinGlyphSide`), its ink
/// centered in the rows' one optical glyph square from the row's lead column, in the band pin's ink and opacity; the
/// row's own icon, color dot or leading status and its title sit one icon column in; and the pin is its own Unpin
/// (`SidebarPinToggle`), so the row's hover controls add no second one. The Debug `ownIcon` look
/// (`SidebarPinnedRowLeading`) draws a row's own icon in the pin's place, as it does in the band.
///
/// It was a small mark in the row's trailing cluster, before the status, with the title on the lead column.
@MainActor
final class WorkspaceRowLeadingPin {
    /// The drawn pin; the row's label says Pinned.
    let mark = DecorativeImageView()
    /// The pin as its own Unpin, made when a drawn pin first offers it.
    private(set) var toggle: SidebarPinToggle?
    /// The row's workspace is pinned inside its group (`SidebarWorkspace.isPinnedInGroup`) and the row draws its content.
    var isPinned = false
    /// Unpins the row's workspace (`wire`); nil offers no Unpin, and the pin is only a mark.
    var onUnpin: (() -> Void)?
    /// The row's workspace, for the toggle's accessibility identifier.
    private var workspace: WorkspaceID?
    /// The pin's opacity with no Unpin preview over it (`paint`).
    private var restAlpha: CGFloat = 1

    init() {
        // Leading glyphs draw at the rows' one optical size, up or down (`SidebarOpticalGlyph`).
        mark.imageScaling = .scaleProportionallyUpOrDown
        mark.isHidden = true
    }

    /// The pin takes presses now, so the row's hover controls show no Unpin of their own (one pin per row, as a pinned
    /// row of the band).
    var isItsOwnUnpin: Bool { toggle?.button.isHidden == false }

    /// The pin's drawn ink in the row's coordinates; nil without a pin (tests).
    var inkFrame: CGRect? {
        guard !mark.isHidden, let image = mark.image, let ink = SidebarGlyphInk.shared.box(of: image, glyph: SidebarItemRowView.pinGlyph) else { return nil }
        return SidebarItemRowView.drawnInk(ink, image: image, in: mark.frame)
    }

    /// The pin unpins workspace `id` through `model`: Unpin Workspace in that direction, never a toggle, which would pin
    /// the row again where the pin predicate disagrees with the drawn row (as the band's rows unpin,
    /// `SidebarRegionView.unpin`); the toggle only without that hook. The hooks are read at the press.
    func wire(_ id: WorkspaceID, model: SidebarModel) {
        workspace = id
        onUnpin = { [weak model] in
            guard let model else { return }
            if let set = model.workspaceSetPinned { set(id, false) } else { model.workspacePin?.toggle(id) }
        }
    }

    /// Places the pin in `row` and returns how far the row's own icon and its title move in: one icon column after a
    /// drawn pin, 0 with none.
    /// - Parameters:
    ///   - row: The row that holds ``mark``.
    ///   - columns: The row's columns; the pin takes the lead column.
    ///   - centerY: The line the row's leading glyphs center on.
    ///   - hasOwnIcon: The row draws an icon or a color dot of its own.
    ///   - takesPresses: The pin offers its Unpin now (not while the row is renamed).
    func layout(in row: NSView, columns: SidebarColumns, centerY: CGFloat, hasOwnIcon: Bool, takesPresses: Bool) -> CGFloat {
        let shows = isPinned && (!hasOwnIcon || !SidebarStyle.pinnedRowLeadsWithOwnIcon)
        // An unpinned row with no pin to clear, nearly every row of a long list: nothing to place.
        guard shows || !mark.isHidden else { return 0 }
        let side = SidebarStyle.pinGlyphSide
        // The image follows `pinGlyphSide`, which moves with the density and the type scale: a stale, smaller image
        // would draw off center in its frame.
        if shows, mark.image?.size.width != side { mark.image = NSImage.icon(.statePinned, size: side, style: .solid) }
        mark.isHidden = !shows
        mark.frame = shows ? frame(side: side, leading: columns.lead, centerY: centerY, in: row) : .zero
        let offers = shows && takesPresses && onUnpin != nil
        if offers, toggle == nil {
            let made = SidebarPinToggle(over: mark, label: Strings.unpinWorkspace)
            made.markRestAlpha = restAlpha
            made.onUnpin = { [weak self] in self?.onUnpin?() }
            row.addSubview(made.button)
            toggle = made
        }
        toggle?.button.setAccessibilityIdentifier(workspace.map { "cmux.sidebar.workspace.\($0.rawValue).leadingPin" })
        toggle?.place(over: mark.frame, enabled: offers)
        return shows ? columns.text - columns.lead : 0
    }

    /// Paints the pin in the band pin's ink at `alpha`, the row's glyph opacity, or clear under the Unpin preview. Call
    /// inside the row's theme scope.
    func paint(alpha: CGFloat) {
        restAlpha = alpha
        toggle?.markRestAlpha = alpha
        mark.alphaValue = toggle?.markAlpha ?? alpha
        mark.setTint(Palette.textSecondary)
    }

    /// The pin's frame by the band's rule: its drawn ink, not its square, centers in the rows' one optical glyph square
    /// that starts at `leading` (`SidebarOpticalGlyph`), the line Home's glyph centers on, on `centerY`, on the device
    /// pixel grid. The pin's ink is much narrower than its square, so the ink, not the square, is what aligns.
    private func frame(side: CGFloat, leading: CGFloat, centerY: CGFloat, in row: NSView) -> NSRect {
        let scale = row.window?.backingScaleFactor ?? 2
        let snap = { (value: CGFloat) in (value * scale).rounded() / scale }
        guard let image = mark.image, let ink = SidebarGlyphInk.shared.box(of: image, glyph: SidebarItemRowView.pinGlyph) else {
            let square = CGRect(x: 0, y: 0, width: side, height: side)
            return NSRect(x: snap(SidebarStyle.bandGlyphX(leading: leading, ink: square)), y: snap(centerY - side / 2), width: side, height: side)
        }
        if let frame = SidebarStyle.rowGlyphOptics.frame(imageSize: image.size, ink: ink, leading: leading, centerY: centerY,
                                                         flipped: row.isFlipped, scale: scale) {
            return frame
        }
        return NSRect(x: snap(SidebarStyle.bandGlyphX(leading: leading, ink: ink)), y: snap(centerY - ink.midY), width: side, height: side)
    }
}
