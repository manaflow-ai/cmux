import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation

// The rail's stretch beside a held drag's slot (`SidebarGroupLine.drop`, `SidebarListView.dropStretch`). Where the slot
// is in the group, that stretch takes the tint the group's header takes as a drop target, so the header and the rail
// beside the slot say together that the card lands in the group. A slot after the group leaves the rail as it is.
extension SidebarGroupLine {
    /// `drop` from the line's top, the view's own y: the top stays where it is while the rows' spring moves the bottom.
    var dropStretch: ClosedRange<CGFloat>? { drop.map { ($0.lowerBound - frame.minY)...($0.upperBound - frame.minY) } }
}

extension GroupLineView {
    /// Paints `dropStretch` in the tint a group header's drop fill has (`GroupHeaderRowView.isDropTarget`), over the
    /// rail's own color. Only a rail takes it: a block or a card grows around the slot, a tree's guide is a hairline,
    /// and Sections draw no line. The view's clip keeps the rail's cap. The tint is never animated on its own: it shows
    /// with the rail it lies on.
    func paintDropStretch() {
        dropMark.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "hidden": NSNull()]
        let rail = background.drawsMembersMark && !isBlock && background != .tree
        guard rail, let stretch = dropStretch, stretch.upperBound > stretch.lowerBound else {
            dropMark.isHidden = true
            return
        }
        performWithTheme { dropMark.backgroundColor = Palette.selectionFill.cgColor }
        dropMark.isHidden = false
        placeDropStretch()
    }

    /// The tint's frame: the stretch, at the rail's width. Laid out again with the rail's shape, so a line painted
    /// before it has a frame takes its width then.
    func placeDropStretch() {
        guard let stretch = dropStretch else { return }
        dropMark.frame = CGRect(x: 0, y: stretch.lowerBound, width: bounds.width, height: stretch.upperBound - stretch.lowerBound)
    }

    /// Reads `sidebar.groupHeader`, `sidebar.groupPalette` (and the Wallpaper palette's color), `sidebar.noColorGroup` and
    /// `sidebar.groupGlass` and repaints once when either changes; one
    /// observation at a time.
    func observedLook() -> (style: SidebarGroupHeaderStyle, palette: GroupPalette, noColor: SidebarNoColorGroupLook, glass: SidebarGroupGlass) {
        let read = {
            _ = (SidebarTunables.groupChromeShapeOn, DesignSettings.shared.groupWallpaperTint)
            return (SidebarGroupHeaderStyle.tunable.value, DesignSettings.shared.sidebarSections.groupPalette, SidebarNoColorGroupLook.tunable.value,
                    SidebarGroupGlass.tunable.value)
        }
        if let paletteTracking, !paletteTracking.registration.isEnded { return read() }
        let (look, registration) = CancellableTracking.track(read) { [weak self] in
            Task { @MainActor [weak self] in self?.needsDisplay = true }
        }
        paletteTracking = registration.held
        return look
    }
}
