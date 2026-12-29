import AppKit
import CmuxNextDesign
import QuartzCore

/// Animates the `±` (`changes`) tool slot in a chat's native top-right toolbar between collapsed (`0`)
/// and expanded (`1`) when a diff appears or clears, without leaving a permanent blank hole when no diff exists.
///
/// While collapsing, the outgoing `changes` button (and its optional glass surface) stays mounted here so
/// `PaneToolbarView.nativeItems` and `nativeButtons` remain 1:1 with the current tool list. Toggling `changes`
/// back on mid-collapse reclaims the mounted button and reverses continuously from the current progress.
@MainActor
final class PaneToolbarChangesSlot {
    static let toolID = "changes"

    struct Collapsing {
        let item: PaneTabRowTool
        let button: TitlebarBandButton
        let glassSurface: PaneToolbarView.NativeGlassSurfaceView?
        let nativeOffset: Int
    }

    struct Slot {
        let button: TitlebarBandButton
        let glassSurface: PaneToolbarView.NativeGlassSurfaceView?
        /// Index into `buttons + nativeButtons`, or `nil` for a collapsing `changes` button.
        let buttonIndex: Int?
        let width: CGFloat
        let gap: CGFloat
        /// `nil` for normal slots; `0...1` for the animated `changes` slot (present or collapsing).
        let changesProgress: CGFloat?
    }

    struct Layout {
        let slots: [Slot]
        let widths: [CGFloat]
        let slotGaps: [CGFloat]
        let order: [Int]
    }

    /// Current animated visibility fraction of the `changes` slot (`0` = fully collapsed, `1` = fully expanded).
    private(set) var progress: CGFloat = 0
    private var startProgress: CGFloat = 0
    private var targetProgress: CGFloat = 0
    private(set) var collapsing: Collapsing?
    private var expandCompletion: (@MainActor () -> Void)?

    /// Called whenever `progress` or collapsing ownership changes so the toolbar updates width and layout.
    var onStep: (@MainActor () -> Void)?

    /// Steps on the window's `MotionClock` so toolbar width, button motion, and tab-strip reflow commit together.
    private(set) var motion: TimedProgress?
    var collapsingButton: TitlebarBandButton? { collapsing?.button }

    private func ensureMotion() -> TimedProgress {
        if let existing = motion { return existing }
        let created = TimedProgress { [weak self] t in self?.step(t) }
        motion = created
        return created
    }

    /// Layer scale factor for the `changes` button at `progress` (`0.6` at `0` up to `1.0` at `1`).
    static func scale(for progress: CGFloat) -> CGFloat { 0.6 + 0.4 * min(max(progress, 0), 1) }

    static func resetLayerTransform(_ view: NSView) {
        guard let layer = view.layer, !CATransform3DIsIdentity(layer.transform) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    /// True when an already-displayed native tool row only added or removed a single `changes` (`±`) tool,
    /// so neighbor buttons stay mounted in-place while `changes` smoothly animates open or closed.
    static func canAnimateToggle(from oldItems: [PaneTabRowTool], to newItems: [PaneTabRowTool],
                                 nativeGlass: Bool, glassCount: Int) -> Bool {
        guard !oldItems.isEmpty, !newItems.isEmpty else { return false }
        guard glassCount == (nativeGlass ? oldItems.count : 0) else { return false }
        let oldChanges = oldItems.count(where: { $0.id == toolID })
        let newChanges = newItems.count(where: { $0.id == toolID })
        guard (oldChanges == 0 && newChanges == 1) || (oldChanges == 1 && newChanges == 0) else { return false }
        let oldOthers = oldItems.filter { $0.id != toolID }
        let newOthers = newItems.filter { $0.id != toolID }
        guard oldOthers.count == newOthers.count else { return false }
        for (old, new) in zip(oldOthers, newOthers) {
            if old.id != new.id || old.symbol != new.symbol || old.text != new.text || old.glass != new.glass {
                return false
            }
        }
        return true
    }

    static func duration(expanding: Bool, in view: NSView) -> TimeInterval {
        guard let window = view.window, Motion.tabs.canAnimate(in: view) else { return 0 }
        return Motion.tabs.duration(expanding ? .appear : .disappear, in: window)
    }

    func stop() { motion?.stop(); expandCompletion = nil }

    /// Immediately settles any in-flight animation to its target and removes finished collapsing views.
    func settle() {
        if let active = motion, active.isRunning {
            active.motionSettle()
        } else if collapsing != nil && targetProgress <= 0 {
            removeCollapsingViews()
            (progress, startProgress) = (0, 0)
            onStep?()
        }
    }

    /// Stops animation, removes any collapsing views, and sets settled state for `present`.
    func snap(present: Bool) {
        motion?.stop()
        expandCompletion = nil
        removeCollapsingViews()
        let value: CGFloat = present ? 1 : 0
        (progress, startProgress, targetProgress) = (value, value, value)
    }

    /// Detaches and returns any collapsing views so the toolbar can fade them out with the rest of the row.
    func takeCollapsingViews() -> [NSView] {
        motion?.stop()
        expandCompletion = nil
        guard let c = collapsing else { return [] }
        collapsing = nil
        (progress, startProgress, targetProgress) = (0, 0, 0)
        return [c.glassSurface, c.button].compactMap { $0 }
    }

    /// Reclaims a still-mounted collapsing `changes` button on mid-collapse reversal so no subviews churn.
    func takeCollapsing(matching item: PaneTabRowTool, glass: Bool) -> Collapsing? {
        guard let c = collapsing, c.item.symbol == item.symbol, c.item.text == item.text,
              c.item.glass == item.glass, (c.glassSurface != nil) == glass else { return nil }
        motion?.stop(); expandCompletion = nil; collapsing = nil
        return c
    }

    /// Animates `changes` expanding from current `progress` to `1`.
    func animateExpand(in view: NSView, duration: TimeInterval, completion: @escaping @MainActor () -> Void) {
        motion?.stop()
        removeCollapsingViews()
        expandCompletion = nil
        startProgress = progress
        targetProgress = 1
        guard duration > 0, progress < 1 else {
            (progress, startProgress, targetProgress) = (1, 1, 1)
            completion()
            return
        }
        expandCompletion = completion
        let active = ensureMotion()
        active.activeCurve = TimedProgress.curve
        active.run(duration: duration, in: view, trace: "toolbar.changes.expand")
    }

    /// Keeps `collapsing` mounted while animating `changes` from current `progress` down to `0`.
    func animateCollapse(collapsing next: Collapsing, in view: NSView, duration: TimeInterval) {
        motion?.stop()
        expandCompletion = nil
        removeCollapsingViews()
        guard duration > 0, progress > 0 else {
            next.button.removeFromSuperview()
            next.glassSurface?.removeFromSuperview()
            (progress, startProgress, targetProgress) = (0, 0, 0)
            return
        }
        collapsing = next
        startProgress = progress
        targetProgress = 0
        let active = ensureMotion()
        active.activeCurve = TimedProgress.curve
        active.run(duration: duration, in: view, trace: "toolbar.changes.collapse")
    }

    private func step(_ t: Double) {
        let clamped = min(max(CGFloat(t), 0), 1)
        progress = min(max(startProgress + (targetProgress - startProgress) * clamped, 0), 1)
        if clamped >= 1 {
            progress = targetProgress
            startProgress = targetProgress
            if targetProgress <= 0 {
                removeCollapsingViews()
            } else if let done = expandCompletion {
                expandCompletion = nil
                done()
            }
        }
        onStep?()
    }

    private func removeCollapsingViews() {
        guard let c = collapsing else { return }
        collapsing = nil; c.button.removeFromSuperview(); c.glassSurface?.removeFromSuperview()
    }

    /// Builds the ordered slot layout for `PaneToolbarView.layout()` and `foldPlan(room:)`.
    func layout(items: [PaneToolbarItem], nativeItems: [PaneTabRowTool],
                buttons: [TitlebarBandButton], nativeButtons: [TitlebarBandButton],
                nativeGlassSurfaces: [PaneToolbarView.NativeGlassSurfaceView], gap: CGFloat) -> Layout {
        var slots: [Slot] = []
        slots.reserveCapacity(buttons.count + nativeButtons.count + (collapsing != nil ? 1 : 0))
        var ranked: [(rank: Int, index: Int)] = []

        for (index, item) in items.enumerated() {
            let slotIndex = slots.count
            slots.append(Slot(button: buttons[index], glassSurface: nil, buttonIndex: index,
                              width: buttons[index].preferredWidth, gap: gap, changesProgress: nil))
            ranked.append((item.alwaysVisible ? -1 : PaneToolbarView.pinnedFoldRank, slotIndex))
        }

        let insertCollapsingAt = (progress > 0 ? collapsing : nil).map { min(max(0, $0.nativeOffset), nativeButtons.count) }

        func appendCollapsingSlot() {
            guard let c = collapsing, progress > 0 else { return }
            let slotIndex = slots.count
            let p = min(max(progress, 0), 1)
            slots.append(Slot(button: c.button, glassSurface: c.glassSurface, buttonIndex: nil,
                              width: c.button.preferredWidth * p, gap: gap * p, changesProgress: p))
            // A collapsing button folds first if the pane narrows mid-collapse so it never displaces a live button.
            ranked.append((-2, slotIndex))
        }

        for (offset, item) in nativeItems.enumerated() {
            if insertCollapsingAt == offset { appendCollapsingSlot() }
            let slotIndex = slots.count
            let button = nativeButtons[offset]
            let glass = nativeGlassSurfaces.indices.contains(offset) ? nativeGlassSurfaces[offset] : nil
            let isAnimatedChanges = item.id == Self.toolID && progress < 1
            let p = isAnimatedChanges ? min(max(progress, 0), 1) : 1
            slots.append(Slot(button: button, glassSurface: glass, buttonIndex: buttons.count + offset,
                              width: button.preferredWidth * p, gap: gap * p,
                              changesProgress: isAnimatedChanges ? p : nil))
            if let rank = PaneToolbarView.foldRank(nativeID: item.id) {
                ranked.append((rank, slotIndex))
            }
        }
        if insertCollapsingAt == nativeButtons.count { appendCollapsingSlot() }

        let order = ranked.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index > $1.index }.map(\.index)
        return Layout(slots: slots, widths: slots.map(\.width), slotGaps: slots.map(\.gap), order: order)
    }

    func activeProgress(nativeItems: [PaneTabRowTool]) -> CGFloat? {
        if collapsing != nil { return progress > 0 ? min(max(progress, 0), 1) : nil }
        return progress < 1 && nativeItems.contains(where: { $0.id == Self.toolID }) ? min(max(progress, 0), 1) : nil
    }

    private func partition(_ allButtons: [TitlebarBandButton], pinnedCount: Int,
                           nativeItems: [PaneTabRowTool]) -> (without: [TitlebarBandButton], with: [TitlebarBandButton]) {
        if let collapsing { return (allButtons, allButtons + [collapsing.button]) }
        guard let offset = nativeItems.firstIndex(where: { $0.id == Self.toolID }) else {
            return (allButtons, allButtons)
        }
        let removeIndex = pinnedCount + offset
        var without = allButtons
        if without.indices.contains(removeIndex) { without.remove(at: removeIndex) }
        return (without, allButtons)
    }

    func intrinsicWidth(buttons: [TitlebarBandButton], nativeButtons: [TitlebarBandButton],
                        nativeItems: [PaneTabRowTool], zoomed: Bool, reservedCount: Int,
                        gap: CGFloat, trailingGap: CGFloat) -> CGFloat {
        func measure(_ list: [TitlebarBandButton]) -> CGFloat {
            let shownCount = list.count + (zoomed ? 1 : 0)
            let count = max(shownCount, reservedCount)
            guard count > 0 else { return 0 }
            let buttonWidth = list.reduce(CGFloat.zero) { $0 + $1.preferredWidth }
            let reservedWidth = CGFloat(max(0, count - list.count)) * Metrics.tabBarControlSide
            let gaps = CGFloat(max(count - 1, 0)) * gap
            return buttonWidth + reservedWidth + gaps + trailingGap
        }
        let allButtons = buttons + nativeButtons
        guard let p = activeProgress(nativeItems: nativeItems) else { return measure(allButtons) }
        let (withoutChanges, withChanges) = partition(allButtons, pinnedCount: buttons.count, nativeItems: nativeItems)
        let base = measure(withoutChanges), full = measure(withChanges)
        return base + (full - base) * p
    }

    func tabRowWidth(buttons: [TitlebarBandButton], nativeButtons: [TitlebarBandButton],
                     nativeItems: [PaneTabRowTool], zoomed: Bool,
                     gap: CGFloat, trailingGap: CGFloat) -> CGFloat {
        func measure(_ list: [TitlebarBandButton]) -> CGFloat {
            let shownCount = list.count + (zoomed ? 1 : 0)
            let buttonWidth = list.reduce(CGFloat.zero) { $0 + $1.preferredWidth }
            let gaps = CGFloat(max(shownCount - 1, 0)) * gap
            return buttonWidth + (zoomed ? 1 : 0) * Metrics.tabBarControlSide + gaps + trailingGap
        }
        let allButtons = buttons + nativeButtons
        guard let p = activeProgress(nativeItems: nativeItems) else { return measure(allButtons) }
        let (withoutChanges, withChanges) = partition(allButtons, pinnedCount: buttons.count, nativeItems: nativeItems)
        let base = measure(withoutChanges), full = measure(withChanges)
        return base + (full - base) * p
    }

    static func fixedWidth(layout: Layout, zoomed: Bool, side: CGFloat, gap: CGFloat) -> CGFloat {
        zoomed ? side + (layout.slots.isEmpty ? 0 : (layout.slots.count == 1 ? layout.slotGaps[0] : gap)) : 0
    }

    static func applyVisuals(to button: TitlebarBandButton, glass: PaneToolbarView.NativeGlassSurfaceView?,
                             progress: CGFloat, revealAlpha: CGFloat) {
        let clamped = min(max(progress, 0), 1)
        if clamped < 1 {
            let alpha = revealAlpha * clamped
            button.alphaValue = alpha
            glass?.alphaValue = alpha
            button.wantsLayer = true
            if let layer = button.layer {
                let s = scale(for: clamped)
                let pivot = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.transform = Motion.scale(s, about: pivot, in: layer)
                CATransaction.commit()
            }
        } else {
            button.alphaValue = revealAlpha
            glass?.alphaValue = revealAlpha
            resetLayerTransform(button)
        }
    }

    func refreshVisuals(in bar: PaneToolbarView?) {
        guard let bar, let p = activeProgress(nativeItems: bar.nativeItems) else { return }
        let revealAlpha: CGFloat = bar.reveal.isRevealed ? 1 : bar.reveal.restAlpha
        if let collapsing {
            Self.applyVisuals(to: collapsing.button, glass: collapsing.glassSurface, progress: p, revealAlpha: revealAlpha)
        } else if let offset = bar.nativeItems.firstIndex(where: { $0.id == Self.toolID }),
                  bar.nativeButtons.indices.contains(offset) {
            let glass = bar.nativeGlassSurfaces.indices.contains(offset) ? bar.nativeGlassSurfaces[offset] : nil
            Self.applyVisuals(to: bar.nativeButtons[offset], glass: glass, progress: p, revealAlpha: revealAlpha)
        }
    }

    func applyCollapsingTint(isPaneFocused: Bool, tint: (Bool) -> NSColor) {
        guard let c = collapsing else { return }
        let lit = c.item.toggled && isPaneFocused
        if c.button.hover.state.selected != lit { c.button.hover.state.selected = lit; c.button.hover.refresh(animated: false) }
        c.button.contentTintColor = tint(lit)
    }

    func applyToggle(to items: [PaneTabRowTool], in bar: PaneToolbarView) {
        if let newIndex = items.firstIndex(where: { $0.id == Self.toolID }) {
            let item = items[newIndex], dur = Self.duration(expanding: true, in: bar)
            let button: TitlebarBandButton, glass: PaneToolbarView.NativeGlassSurfaceView?
            if let reused = takeCollapsing(matching: item, glass: bar.nativeGlass) {
                (button, glass) = (reused.button, reused.glassSurface)
            } else {
                snap(present: false)
                (button, glass) = bar.makeNativeButton(for: item, index: newIndex, addToReveal: dur <= 0)
            }
            bar.nativeButtons.insert(button, at: newIndex)
            if let glass { bar.nativeGlassSurfaces.insert(glass, at: newIndex) }
            bar.nativeItems = items
            for (index, tool) in items.enumerated() { bar.configureNativeButton(bar.nativeButtons[index], index: index, item: tool) }
            if dur > 0 {
                bar.reveal.remove(button)
                let revealAlpha: CGFloat = bar.reveal.isRevealed ? 1 : bar.reveal.restAlpha
                Self.applyVisuals(to: button, glass: glass, progress: progress, revealAlpha: revealAlpha)
                animateExpand(in: bar, duration: dur) { [weak bar, weak button, weak glass] in
                    guard let bar, let button, bar.nativeButtons.contains(where: { $0 === button }) else { return }
                    bar.reveal.add(button)
                    glass?.alphaValue = bar.reveal.isRevealed ? 1 : bar.reveal.restAlpha
                    Self.resetLayerTransform(button)
                }
            } else {
                snap(present: true)
                bar.reveal.add(button)
                glass?.alphaValue = bar.reveal.isRevealed ? 1 : bar.reveal.restAlpha
                Self.resetLayerTransform(button)
            }
            return
        }
        guard let oldIndex = bar.nativeItems.firstIndex(where: { $0.id == Self.toolID }) else { return }
        let oldItem = bar.nativeItems[oldIndex], button = bar.nativeButtons.remove(at: oldIndex)
        let glass = bar.nativeGlass && bar.nativeGlassSurfaces.indices.contains(oldIndex) ? bar.nativeGlassSurfaces.remove(at: oldIndex) : nil
        bar.nativeItems = items
        for (index, tool) in items.enumerated() { bar.configureNativeButton(bar.nativeButtons[index], index: index, item: tool) }
        bar.reveal.remove(button)
        let revealAlpha: CGFloat = bar.reveal.isRevealed ? 1 : bar.reveal.restAlpha
        Self.applyVisuals(to: button, glass: glass, progress: progress, revealAlpha: revealAlpha)
        (button.isEnabled, button.pressMenu, button.menuProvider, button.onMenuOpenChange) = (false, nil, nil, nil)
        let next = Collapsing(item: oldItem, button: button, glassSurface: glass, nativeOffset: oldIndex)
        animateCollapse(collapsing: next, in: bar, duration: Self.duration(expanding: false, in: bar))
    }
}
