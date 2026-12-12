public import AppKit
public import CmuxNextDesign

// The sidebar's width slide moves its panel, so its titlebar row's controls (the + and its chooser,
// the Priority bell, the accessory) travel with the panel's edge. The window's toolbar band (toggle,
// Back, Forward) closes up toward the traffic lights over the same frames, and the row used to slide
// over the band and the traffic lights to the window's edge in a few frames: the + read as jumping to
// the left. The row now stops at the band's trailing edge on screen and rides it while the sidebar's
// edge closes over it, so a collapse slides the + left into the band and the clip takes it there; an
// expand runs the same frames backwards. At rest the floor is the full band's edge, where the row
// already starts (`titlebarLeadingReserve`), so nothing moves. Over a right sidebar the band sits at the
// window's right edge (R109) and the same rule runs mirrored: the row ends at the band's leading edge
// (`titlebarControlsCeiling`) and rides it while the sidebar's leading edge closes over it.
extension SidebarViewComponents {
    /// The row's controls that keep clear of the toolbar band.
    var titlebarRowControls: [NSView] {
        [newButton as NSView?, newWorkspaceOptionsButton, priorityButton, titlebarAccessory].compactMap { $0 }.filter { !$0.isHidden }
    }

    /// Moves the row's controls right by just enough that the leftmost starts at
    /// `titlebarControlsFloor` (window x), or left by just enough that the rightmost ends at
    /// `titlebarControlsCeiling` (a right sidebar's band, R109), and back once neither reaches them. Runs in
    /// this view's layout and in the container's, which runs every frame of the width slide and
    /// passes this view's x in the window (`originInWindow`) since the panel's frame is set after it.
    func keepTitlebarControlsClearOfBand(originInWindow: CGFloat? = nil) {
        let controls = titlebarRowControls
        guard let restingMinX = controls.map({ $0.frame.minX - titlebarRowShift }).min(),
              let restingMaxX = controls.map({ $0.frame.maxX - titlebarRowShift }).max() else {
            titlebarRowShift = 0
            return
        }
        let local = { (x: CGFloat) in originInWindow.map { x - $0 } ?? self.convert(CGPoint(x: x, y: 0), from: nil).x }
        var shift: CGFloat = 0
        if window != nil {
            if let floor = titlebarControlsFloor { shift = max(0, local(floor) - restingMinX) }
            if let ceiling = titlebarControlsCeiling { shift = min(0, local(ceiling) - restingMaxX) }
            let pixels = max(window?.backingScaleFactor ?? 2, 1)
            shift = (shift * pixels).rounded() / pixels
        }
        let delta = shift - titlebarRowShift
        guard delta != 0 else { return }
        titlebarRowShift = shift
        for control in controls { control.frame.origin.x += delta }
    }
}

extension SidebarView {
    /// The window root's toolbar band, each layout (`ToolbarBandPlacement`): the open band in the root (`open`, as
    /// wide as `rowWidth`) and the band on screen now in the window (`onScreen`). Over a left sidebar the traffic
    /// lights and the band are over this header: the row starts after the open band and rides its trailing edge on
    /// screen. Over a right one the band sits at this header's trailing end (R109): the row ends before the open band
    /// and rides its leading edge on screen.
    public func followToolbarBand(side: SidebarSide, open: CGRect, rowWidth: CGFloat, onScreen: CGRect) {
        let left = side == .left
        headerHasWindowControls = left
        titlebarLeadingReserve = left ? open.maxX + Metrics.space2 : Metrics.space3
        titlebarTrailingReserve = left ? 0 : rowWidth - open.minX + Metrics.space2
        (titlebarControlsFloor, titlebarControlsCeiling) = left ? (onScreen.maxX + Metrics.space2, nil) : (nil, onScreen.minX - Metrics.space2)
    }
}
