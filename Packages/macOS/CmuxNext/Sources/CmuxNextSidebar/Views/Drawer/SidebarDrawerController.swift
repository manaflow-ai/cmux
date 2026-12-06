import AppKit
import CmuxNextCompat
import CmuxNextDesign
import QuartzCore

/// Coordinates the swipe-in sidebar drawer inside ``SidebarContainerView``:
/// 1:1 trackpad swipe tracking, smooth drawer width and translation motion, and
/// keeping the workspace panel and drawer flush with zero gap or overlap.
@MainActor
final class SidebarDrawerController {
    let drawerView = SidebarDrawerView()
    private weak var container: SidebarContainerView?
    private weak var clip: NSView?
    private weak var panel: NSView?

    private var pager: SidebarDrawerPager?
    private var samples: [(time: TimeInterval, dx: CGFloat)] = []
    /// Current normalized reveal progress: 0 = workspace sidebar, 1 = drawer open.
    private(set) var progress: CGFloat = 0
    private var observation: OwnedTask?
    private var settleMotion: TimedProgress?
    private var settleLeg: (fromProgress: CGFloat, toProgress: CGFloat, fromWidth: CGFloat, toWidth: CGFloat)?
    private var ownsWidthAnimation = false
    private var lastSynced: (mode: SidebarDrawerMode, content: SidebarDrawerContent, side: SidebarSide)?

    var isInteractive: Bool { pager != nil || settleMotion?.isRunning == true }

    func mount(in container: SidebarContainerView, clip: NSView, panel: NSView) {
        self.container = container
        self.clip = clip
        self.panel = panel
        drawerView.translatesAutoresizingMaskIntoConstraints = true
        drawerView.side = container.side
        drawerView.titlebarHeight = container.sidebarView.titlebarHeight
        drawerView.isHidden = !container.model.drawer.isOpen
        clip.addSubview(drawerView)

        drawerView.onSelectMode = { [weak container] mode in
            container?.model.drawer.mode = mode
        }
        drawerView.onClose = { [weak self] in
            self?.setOpen(false)
        }
        drawerView.onAction = { [weak container] action in
            container?.model.drawer.onAction?(action)
        }
        drawerView.onHorizontalScroll = { [weak self] phase, dx, time in
            self?.handleScroll(phase, deltaX: dx, time: time)
        }
        container.sidebarView.drawerChrome.onHorizontalScroll = { [weak self] phase, dx, time in
            self?.handleScroll(phase, deltaX: dx, time: time)
        }
        container.sidebarView.drawerChrome.onToggle = { [weak self] in
            guard let container = self?.container else { return }
            self?.setOpen(!container.model.drawer.isOpen)
        }
        settleMotion = TimedProgress { [weak self] t in self?.stepSettle(t) }
        syncContent()
        snap()
        observe(model: container.model)
    }

    private func observe(model: SidebarModel) {
        // task-owner: SidebarDrawerController (OwnedTask cancels on deinit); event-driven via ObservationStream.
        observation = Task { [weak self] in
            for await _ in ObservationStream({
                (model.drawer.isOpen, model.drawer.mode, model.drawer.content,
                 model.style, model.presentation, model.isRailOpen, model.isFloating)
            }) {
                self?.syncFromModel()
            }
        }.owned()
    }

    private func syncFromModel() {
        guard let container else { return }
        if container.model.style == .rail, container.model.drawer.isOpen {
            container.model.drawer.isOpen = false
        }
        let drawer = container.model.drawer
        let key = (drawer.mode, drawer.content, container.side)
        if lastSynced == nil || lastSynced?.mode != key.0 || lastSynced?.content != key.1 || lastSynced?.side != key.2 {
            syncContent()
        }
        syncModelOpenState()
    }

    func syncContent() {
        guard let container else { return }
        let drawer = container.model.drawer
        lastSynced = (drawer.mode, drawer.content, container.side)
        drawerView.side = container.side
        drawerView.titlebarHeight = container.sidebarView.titlebarHeight
        drawerView.show(mode: drawer.mode, content: drawer.content)
        container.sidebarView.drawerChrome.updateBadge(count: drawer.content.totalAttentionCount, in: container.sidebarView)
    }

    func syncSide() {
        syncContent()
        layoutInClip()
    }

    func handleResizeDrag(proposed: CGFloat) {
        guard let container else { return }
        let closeLimit = min(container.model.width + 44, SidebarDrawerState.defaultWidth - 60)
        if proposed < container.widthConstraint.constant, proposed < closeLimit {
            container.handle.endDrag()
            setOpen(false)
        } else {
            let clamped = min(max(proposed, SidebarDrawerState.defaultWidth), SidebarDrawerState.maxWidth)
            container.model.drawer.customWidth = clamped
            container.targetWidth = clamped
            container.widthConstraint.constant = clamped
            layoutInClip()
        }
    }

    func snap() {
        guard let container else { return }
        stopSettle()
        pager = nil
        if ownsWidthAnimation {
            ownsWidthAnimation = false
            container.isWidthAnimating = false
        }
        let open = container.model.drawer.isOpen && !container.isPanelCollapsed && container.model.style != .rail
        progress = open ? 1 : 0
        applyGeometry(progress: progress)
        updateVisibility(settled: true)
    }

    func closeForEditing() {
        guard let container else { return }
        stopSettle()
        pager = nil
        if ownsWidthAnimation {
            ownsWidthAnimation = false
            container.isWidthAnimating = false
        }
        container.model.drawer.isOpen = false
        progress = 0
        let baseW = container.model.width
        container.widthConstraint.constant = baseW
        container.targetWidth = baseW
        applyGeometry(progress: 0, containerWidth: baseW)
        updateVisibility(settled: true)
    }

    func setOpen(_ open: Bool) {
        guard let container else { return }
        if open, container.model.style == .rail { return }
        if container.model.isHidden, open {
            stopSettle()
            pager = nil
            container.model.drawer.isOpen = true
            progress = 1
            applyGeometry(progress: 1)
            updateVisibility(settled: true)
            container.model.presentation = .shown
            return
        }
        if container.model.drawer.isOpen != open {
            container.model.drawer.isOpen = open
        }
        animate(toOpen: open)
    }

    func syncModelOpenState() {
        guard let container, pager == nil else { return }
        if container.isPanelCollapsed || container.model.style == .rail {
            if progress > 0.001 || !drawerView.isHidden || settleLeg != nil {
                snap()
            }
            return
        }
        let wanted: CGFloat = container.model.drawer.isOpen ? 1 : 0
        if let leg = settleLeg, abs(leg.toProgress - wanted) < 0.001 { return }
        guard abs(progress - wanted) > 0.001 else {
            updateVisibility(settled: true)
            return
        }
        animate(toOpen: wanted > 0.5)
    }

    func layoutInClip() {
        if let container { drawerView.titlebarHeight = container.sidebarView.titlebarHeight }
        applyGeometry(progress: progress)
    }

    // MARK: Interactive 1:1 Swipe

    func handleScroll(_ phase: ProfileSwipeTracker.Phase, deltaX: CGFloat, time: TimeInterval) {
        guard let container, !container.model.isHidden, container.model.style != .rail else { return }
        let drawerW = container.model.drawer.resolvedWidth(baseSidebarWidth: container.model.width)
        switch phase {
        case .began:
            stopSettle()
            pager = SidebarDrawerPager(isOpen: container.model.drawer.isOpen, initialProgress: progress)
            samples = [(time, deltaX)]
            ownsWidthAnimation = true
            container.isWidthAnimating = true
            updateVisibility(settled: false)
            applyDrag(deltaX: deltaX, drawerWidth: drawerW)
        case .changed:
            if pager == nil {
                stopSettle()
                pager = SidebarDrawerPager(isOpen: container.model.drawer.isOpen, initialProgress: progress)
                samples = []
                ownsWidthAnimation = true
                container.isWidthAnimating = true
                updateVisibility(settled: false)
            }
            samples.append((time, deltaX))
            samples.removeAll { time - $0.time > 0.1 }
            applyDrag(deltaX: deltaX, drawerWidth: drawerW)
        case .ended:
            releaseDrag(drawerWidth: drawerW)
        case .momentum:
            if pager != nil { releaseDrag(drawerWidth: drawerW) }
        }
    }

    private func applyDrag(deltaX: CGFloat, drawerWidth: CGFloat) {
        guard let container, var active = pager else { return }
        active.drag(by: deltaX, width: drawerWidth, side: container.side)
        pager = active
        progress = active.progress
        let baseW = container.model.width
        let width = baseW + (drawerWidth - baseW) * progress
        container.widthConstraint.constant = width
        container.targetWidth = width
        applyGeometry(progress: progress, drawerWidth: drawerWidth, containerWidth: width)
    }

    private func releaseDrag(drawerWidth: CGFloat) {
        guard let container, let active = pager else { return }
        pager = nil
        let span = (samples.last?.time ?? 0) - (samples.first?.time ?? 0)
        let velocity = span > 0 ? samples.dropFirst().reduce(0) { $0 + $1.dx } / span : 0
        let open = active.targetOpen(velocity: velocity, width: drawerWidth, side: container.side)
        samples = []
        if container.model.drawer.isOpen != open {
            container.model.drawer.isOpen = open
        }
        animate(toOpen: open)
    }

    // MARK: Settle Animation

    private func animate(toOpen open: Bool) {
        guard let container, let settleMotion else { return }
        let baseW = container.model.width
        let drawerW = container.model.drawer.resolvedWidth(baseSidebarWidth: baseW)
        let targetProgress: CGFloat = open ? 1 : 0
        let targetW = open ? drawerW : baseW
        let startW = container.widthConstraint.constant
        let startP = progress
        guard abs(targetProgress - startP) > 0.001 || abs(targetW - startW) > 0.5 else {
            progress = targetProgress
            applyGeometry(progress: progress)
            updateVisibility(settled: true)
            if ownsWidthAnimation {
                ownsWidthAnimation = false
                container.isWidthAnimating = false
            }
            return
        }
        updateVisibility(settled: false)
        ownsWidthAnimation = true
        container.isWidthAnimating = true
        container.targetWidth = targetW
        settleLeg = (startP, targetProgress, startW, targetW)
        let token: MotionSpring = open ? .appear : .disappear
        container.armWidthMotionWatchdog(token)
        let duration = Motion.sidebar.canAnimate(in: container) ? Motion.sidebar.duration(token, in: container.window) : 0
        settleMotion.activeCurve = TimedProgress.drawerCurve
        settleMotion.run(duration: duration, in: container, trace: "sidebar.drawer") { [weak self] in
            self?.finishSettle(open: open)
        }
    }

    private func stepSettle(_ t: Double) {
        guard let container, let leg = settleLeg else { return }
        let f = CGFloat(t)
        progress = leg.fromProgress + (leg.toProgress - leg.fromProgress) * f
        let width = leg.fromWidth + (leg.toWidth - leg.fromWidth) * f
        container.widthConstraint.constant = width
        applyGeometry(progress: progress, containerWidth: width)
        if t >= 1 { settleLeg = nil }
    }

    private func finishSettle(open: Bool) {
        guard let container else { return }
        settleLeg = nil
        progress = open ? 1 : 0
        let baseW = container.model.width
        let targetW = open ? container.model.drawer.resolvedWidth(baseSidebarWidth: baseW) : baseW
        container.widthConstraint.constant = targetW
        container.targetWidth = targetW
        applyGeometry(progress: progress, containerWidth: targetW)
        updateVisibility(settled: true)
        container.superview?.layoutSubtreeIfNeeded()
        ownsWidthAnimation = false
        container.isWidthAnimating = false
        if open, let window = container.window,
           (window.firstResponder as? NSView)?.isDescendant(of: drawerView) != true {
            _ = FocusRoute(.person, "moving focus into the sidebar drawer").moveKeyboard(in: window, to: drawerView)
        }
        container.refreshHover()
    }

    private func stopSettle() {
        settleMotion?.stop()
        settleLeg = nil
    }

    // MARK: Geometry & Visibility

    /// Places `drawerView` and shifts `panel` so their facing edges remain flush at every progress.
    private func applyGeometry(progress p: CGFloat, drawerWidth: CGFloat? = nil, containerWidth: CGFloat? = nil) {
        guard let container, let clip, let panel else { return }
        let baseW = container.model.width
        let drawerW = drawerWidth ?? container.model.drawer.resolvedWidth(baseSidebarWidth: baseW)
        let reach = container.isPanelCollapsed ? 0 : container.paneReach
        let currentW = (containerWidth ?? container.widthConstraint.constant) + reach
        let height = clip.bounds.height
        let drawerX: CGFloat = container.side == .left
            ? (p - 1) * drawerW
            : currentW - p * drawerW
        drawerView.frame = NSRect(x: drawerX, y: 0, width: drawerW, height: height)

        let shiftX: CGFloat = container.side == .left ? p * baseW : -p * baseW
        panel.wantsLayer = true
        Motion.sidebar.transaction(nil) {
            panel.layer?.transform = CATransform3DMakeTranslation(shiftX, 0, 0)
        }
    }

    private func updateVisibility(settled: Bool) {
        guard let container, let panel else { return }
        if !settled {
            drawerView.isHidden = false
            SidebarHiddenState.apply(false, to: panel)
        } else if progress >= 0.999 {
            drawerView.isHidden = false
            SidebarHiddenState.apply(true, to: panel)
        } else {
            drawerView.isHidden = true
            SidebarHiddenState.apply(container.isPanelCollapsed, to: panel)
        }
    }
}
