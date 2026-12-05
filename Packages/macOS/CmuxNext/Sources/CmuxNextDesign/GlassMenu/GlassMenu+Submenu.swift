import AppKit

/// How a drawn menu's submenu opens under the pointer (``SubmenuMotion``): the system menu's rest on the row
/// before it opens (and on another row before an open one closes), then one frame, or one of the variations.
extension GlassMenu {
    /// The pointer reached row `index`: it lights at once; a submenu opens, or the open one closes, after the rest.
    func hoverRow(_ index: Int) {
        parentMenu?.childHovered()
        submenuTimer.cancel()
        pendingSubmenu = nil
        let delay = SubmenuMotion.active.hoverDelay
        guard delay > .zero else { return hovered(index) }
        list.highlight(index)
        let opens = list.row(at: index)?.item.map { $0.isEnabled && $0.submenu != nil } ?? false
        if opens, let child, childRow == index, child.isShown { return }
        if !opens, child == nil { return takeKeys() }
        let rest: () -> Void = { [weak self] in
            guard let self, !self.closed, self.list.highlightedIndex == index else { return }
            self.pendingSubmenu = nil
            self.hovered(index)
        }
        pendingSubmenu = rest
        submenuTimer.schedule(after: delay) { @MainActor [weak self] in self?.pendingSubmenu?() }
    }

    /// The pointer is in this menu's open submenu: its row stays lit and the submenu stays open.
    func childHovered() {
        submenuTimer.cancel()
        pendingSubmenu = nil
        if let childRow, list.highlightedIndex != childRow { list.highlight(childRow) }
        parentMenu?.childHovered()
    }

    /// Ends the pointer's rest now, as its timer would (tests).
    func openPendingSubmenuNow() {
        submenuTimer.cancel()
        let pending = pendingSubmenu
        pendingSubmenu = nil
        pending?()
    }

    /// The submenu `next` opens in the motion chosen; ``SubmenuMotion/system`` and ``SubmenuMotion/immediate``
    /// show it in one frame, as every menu opens.
    func animateOpen(of next: GlassMenu) {
        let motion = SubmenuMotion.active
        guard motion.duration > 0, Motion.canAnimate(in: next.list), let layer = next.surface.layer else { return }
        let fromLeft = next.panel.frame.midX >= panel.frame.midX
        // motion: allow Debug "Submenu motion" variations, compared against the system's one-frame open
        let group = CAAnimationGroup()
        // motion: allow Debug "Submenu motion" variations, compared against the system's one-frame open
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        var animations: [CAAnimation] = [fade]
        switch motion {
        case .slide:
            // motion: allow Debug "Submenu motion" variation: the submenu slides out of its parent
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = fromLeft ? -8 : 8
            slide.toValue = 0
            animations.append(slide)
        case .grow:
            // motion: allow Debug "Submenu motion" variation: the submenu grows from 96 %
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.96
            grow.toValue = 1
            animations.append(grow)
        case .system, .immediate, .fade:
            break
        }
        group.animations = animations
        group.duration = motion.duration
        group.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion: allow Debug "Submenu motion" variations
        layer.add(group, forKey: "submenuOpen")
    }
}
