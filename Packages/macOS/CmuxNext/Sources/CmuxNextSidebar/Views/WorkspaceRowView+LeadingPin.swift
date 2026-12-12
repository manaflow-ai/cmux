import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A workspace pinned inside its group leads with its pin, as a loose pinned row does (`SidebarItemRowView`): the pin's
/// ink in the icon column, the row's own icon and title one icon column in, and the pin as its own Unpin
/// (`SidebarPinToggle`). The pin used to sit in the trailing cluster, so the two kinds of pinned row did not match.
/// The pin's Unpin is in `interactiveSubviews`: the row's hit test returns only those views.
extension WorkspaceRowView {
    /// The row's icon: a row pinned in its group leads with its pin whatever its shown tab is, as a loose pinned row
    /// does (`SidebarItemInfo.droppingShownTabIcon`): a tab's favicon is not the workspace's icon.
    func leadingPinIcon(_ ws: SidebarWorkspace, shown: WorkspaceIcon?) -> WorkspaceIcon? {
        ws.isPinnedInGroup && ws.iconFromShownTab ? nil : shown
    }

    /// The leading pin's opacity, as a loose pinned row's (`SidebarItemRowView`): the glyph opacity, its Unpin's on hover.
    func inkLeadingPin() {
        pinToggle?.markRestAlpha = pinRestAlpha
        pinMark.alphaValue = pinToggle?.markAlpha ?? pinRestAlpha
    }

    /// Lays out the leading pin on `columns` at `centerY` and returns whether it shows and the columns after it (the
    /// row's own `columns` when it does not). The Debug `ownIcon` look draws a row's own icon in the pin's place
    /// (`SidebarStyle.pinnedRowLeadsWithOwnIcon`), as a loose pinned row does.
    func layoutLeadingPin(columns: SidebarColumns, centerY: CGFloat) -> (shows: Bool, inner: SidebarColumns) {
        let shows = pinMark.image != nil && (iconKind == nil || !SidebarStyle.pinnedRowLeadsWithOwnIcon)
        pinMark.isHidden = !shows
        defer { layoutPinToggle(shows: shows && !renaming) }
        guard shows else { return (false, columns) }
        // Secondary ink, as a loose pinned row's pin. Set in layout, which runs again on a theme change, not in
        // `updateLayer` (display-pass audit: a view written there displays the window a second time).
        performWithTheme { pinMark.setTint(Palette.textSecondary) }
        let side = SidebarStyle.pinGlyphSide
        // `configure` sets the image; a density or type scale change since then moves `pinGlyphSide`.
        if pinMark.image?.size.width != side { pinMark.image = NSImage.icon(.statePinned, size: side, style: .solid) }
        let scale = window?.backingScaleFactor ?? 2
        let ink = pinMark.image.flatMap { SidebarGlyphInk.shared.box(of: $0, glyph: SidebarItemRowView.pinGlyph) }
        // One optical square for every pinned row's pin (`SidebarStyle.rowGlyphOptics`), from the icon column's edge.
        if let image = pinMark.image, let ink,
           let frame = SidebarStyle.rowGlyphOptics.frame(imageSize: image.size, ink: ink, leading: columns.lead, centerY: centerY,
                                                         flipped: isFlipped, scale: scale) {
            pinMark.frame = frame
        } else {
            // No optical frame: the loose row's fallback (`SidebarItemRowView.pinGlyphFrame`), its ink on the band's glyph x.
            let snap = { (value: CGFloat) in (value * scale).rounded() / scale }
            let box = ink ?? CGRect(x: 0, y: 0, width: side, height: side)
            pinMark.frame = NSRect(x: snap(SidebarStyle.bandGlyphX(leading: columns.lead, ink: box)), y: snap(centerY - box.midY),
                                   width: side, height: side)
        }
        let inner = SidebarStyle.columns(rowWidth: columns.rowWidth, depth: columns.depth,
                                         leadingOffset: columns.leadingOffset + columns.text - columns.lead)
        return (true, inner)
    }

    /// The pin's resting opacity: the glyph opacity, dimmed on an archived row as its icon is.
    var pinRestAlpha: CGFloat { (isArchived ? SidebarStyle.archivedAlpha : 1) * SidebarStyle.glyphOpacity }

    /// The pin's drawn ink in the row's coordinates; nil without a pin (tests).
    var pinInkFrame: CGRect? {
        guard !pinMark.isHidden, let image = pinMark.image,
              let ink = SidebarGlyphInk.shared.box(of: image, glyph: SidebarItemRowView.pinGlyph) else { return nil }
        return SidebarItemRowView.drawnInk(ink, image: image, in: pinMark.frame)
    }

    /// A press on the drawn pin unpins, and under the pointer it previews the unpinned row (`SidebarPinToggle`), as a
    /// loose pinned row's pin does. Made when a pinned row first offers Unpin.
    private func layoutPinToggle(shows: Bool) {
        let offers = shows && onUnpin != nil
        if offers, pinToggle == nil {
            let toggle = SidebarPinToggle(over: pinMark, label: Strings.unpinWorkspace)
            toggle.markRestAlpha = pinRestAlpha
            toggle.onUnpin = { [weak self] in self?.onUnpin?() }
            addSubview(toggle.button)
            pinToggle = toggle
        }
        if let id = lastConfiguration?.0.id {
            pinToggle?.button.setAccessibilityIdentifier("cmux.sidebar.workspace.\(id.rawValue).leadingPin")
        }
        pinToggle?.place(over: pinMark.frame, enabled: offers)
    }
}
