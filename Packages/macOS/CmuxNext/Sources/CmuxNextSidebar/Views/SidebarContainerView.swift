public import AppKit
public import CmuxNextDesign
import CmuxNextCompat
import CmuxNextWakeups
import Observation

/// The sidebar: clear over the window's one backdrop (the solid surface
/// token, or the root material and its tint), with no fill, panel, border
/// or seam (plans/cmux-next/windows.md). It owns its width.
///
/// Pin the edge of `side` (leading by default), top, and bottom; the view
/// animates its own width constraint between the user's width
/// (`SidebarModel.presentation == .shown`) and 0 (`.hidden`), and follows
/// live resizing through the handle on the edge facing the content.
/// Neighbors should attach to that edge so they follow and reach the window
/// edge when the sidebar hides.
///
/// While the width animates, the sidebar content keeps its full width and
/// slides out past the window edge (a clip view hides the overflow), so
/// rows never reflow mid-animation. Once hidden, the content is
/// `isHidden`: it cannot hold focus, take drops or appear to VoiceOver.
public final class SidebarContainerView: NSView {
    public let sidebarView: SidebarView
    public let model: SidebarModel
    /// The width constraint this view drives. Do not add another.
    /// Built in init (lazy because it anchors self; no IUO).
    public private(set) lazy var widthConstraint: NSLayoutConstraint = widthAnchor.constraint(equalToConstant: model.displayWidth)

    /// Clips the sliding panel to the container's (animating) width.
    private let clip = NSView()
    /// The reach currently visible during a slide, derived from the clip rather than the logical
    /// container width so hover columns and page occlusion follow the panel as it gives the gutter back.
    public var visualPaneReach: CGFloat { max(0, clip.frame.width - bounds.width) }

    /// The Card surface reaches beyond the container's logical width. AppKit's hit-test walk
    /// stops at a view's bounds, so forward points in the visual reach to the extended panel.
    /// AppKit supplies `point` in this view's superview coordinates (the same convention used by
    /// the row hit-test overrides), so convert once before testing the local bounds. This matters
    /// for a right-hand sidebar: treating the superview point as local shifts the reach across the
    /// pane and lets the sidebar claim clicks that belong to the card.
    override public func hitTest(_ point: NSPoint) -> NSView? {
        if let hit = super.hitTest(point) { return hit }
        guard !isHiddenOrHasHiddenAncestor, alphaValue > 0, visualPaneReach > 0 else { return nil }
        let local = convert(point, from: superview)
        var expanded = bounds
        if side == .left { expanded.size.width += visualPaneReach }
        else { expanded.origin.x -= visualPaneReach; expanded.size.width += visualPaneReach }
        guard expanded.contains(local) else { return nil }
        for child in subviews.reversed() {
            if let hit = child.hitTest(local) { return hit }
        }
        return self
    }
    /// Holds the sidebar at `model.width`, pinned to the clip's edge that
    /// faces the content (`side`). Internal: the float's card look is set on it
    /// (`SidebarContainerView+Float`).
    let panel = NSView()
    /// The panel's top and bottom pins: 0, or the float's inset from the window edges.
    lazy var panelTop: NSLayoutConstraint = panel.topAnchor.constraint(equalTo: clip.topAnchor)
    lazy var panelBottom: NSLayoutConstraint = panel.bottomAnchor.constraint(equalTo: clip.bottomAnchor)
    /// The sidebar floats over the content (``SidebarModel/isFloating``), or is still sliding
    /// out after it did: the card look, no pane reach and no resize handle. It ends when the
    /// slide out lands or the sidebar is shown. The window pins its content to the window edge
    /// meanwhile, so nothing beside the sidebar moves (``onFloatOverlayChange``).
    public internal(set) var isFloatOverlay = false {
        didSet {
            guard isFloatOverlay != oldValue else { return }
            applyFloatLook()
            onFloatOverlayChange?(isFloatOverlay)
        }
    }
    /// Called when ``isFloatOverlay`` changes.
    public var onFloatOverlayChange: ((Bool) -> Void)?
    /// ``floatCornerRadius``'s storage (`SidebarContainerView+Float`).
    var floatCornerRadiusValue: CGFloat = 0
    /// Casts the floating card's shadow, under the panel in the clip.
    let floatShadowLayer = CALayer(); var floatShadowCache = ShadowPathCache()
    /// The float card's surface: the overlays' shared glass (solid only under Reduce Transparency).
    let floatGlass = Glass.makeOverlayPanel(interactive: false)
    /// The clip's layer: the float unclips it so the card's shadow shows.
    var clipLayer: CALayer? { clip.layer }
    /// Internal, not private: the resize drag sets it from its own file
    /// (`SidebarContainerView+Resize`).
    lazy var panelWidth: NSLayoutConstraint = panel.widthAnchor.constraint(equalToConstant: model.width + paneReach)
    /// The reach used by the last applied style, so a Card/flat or rail switch retargets the clip
    /// even when the sidebar width itself is already settled.
    private var lastPaneReach: CGFloat = 0
    /// The clip extends into the curved pane gutter while the sidebar is shown.
    /// Internal so the side and motion extensions can retarget it without a second layout model.
    lazy var clipLeading: NSLayoutConstraint = clip.leadingAnchor.constraint(equalTo: leadingAnchor)
    lazy var clipTrailing: NSLayoutConstraint = clip.trailingAnchor.constraint(equalTo: trailingAnchor)
    let handle: SidebarResizeHandle
    /// The thin rail (`sidebar.style` = rail) and its open state (`SidebarContainerView+Rail`).
    public let railView = SidebarRailView()
    let railCards = SidebarRailHoverCards()
    private var observation: Task<Void, Never>?
    /// Width the constraint is at or animating to. The animator reports
    /// intermediate constants, so compare against this instead. Internal for
    /// the same reason as `panelWidth`.
    var targetWidth: CGFloat
    /// Bumped per width animation; a stale completion does nothing.
    private var animationGeneration = 0
    /// Completion gates for the optional opacity leg. Width and opacity use
    /// separate tokens, so a reduced-motion fade can finish after the width
    /// snaps without exposing a panel that is not ready to be hidden.
    private var widthCompletedGeneration: Int?
    private var fadeCompletedGeneration: Int?
    /// The collapse prototype used by the current transition. Keeping it
    /// alongside the width target lets a Debug Settings change retarget a
    /// transition already in flight without changing the default geometry.
    private var targetCollapseMotion: SidebarCollapseMotionVariant
    /// Whether the width is animating now: every frame of it moves the content
    /// edge beside the sidebar, so content whose resize is costly (a terminal's
    /// PTY grid) holds it until the landing
    /// (`ContentAreaMotionHosting`, `onWidthMotionChange`).
    /// Set only inside this package: `apply()` starts the motion and the
    /// animation's completion, `snap()`, a drag or the watchdog
    /// (`SidebarContainerView+WidthMotion`) end it. `internal(set)` and not
    /// `private(set)` because the watchdog lives in that file.
    public internal(set) var isWidthAnimating = false {
        didSet {
            guard isWidthAnimating != oldValue else { return }
            if !isWidthAnimating { widthMotionWatchdog.cancel(); applySurfaceFill() }
            onWidthMotionChange?(isWidthAnimating)
        }
    }
    /// Called when the width starts and stops animating. The window tells its
    /// content when the motion lands (`NSView.notifyPaneMotionSettled`).
    public var onWidthMotionChange: ((Bool) -> Void)?
    /// Paces hover refreshes while the width animates. Hover follows views
    /// sliding under a still pointer (cx-3wu5), which needs no 120 Hz: a
    /// refresh walks every hover target of the window, so one deadline is
    /// pending at a time and the landing runs the last refresh.
    let hoverRefresh = DemandTimer(owner: "sidebar.hover-refresh")
    static let hoverRefreshDelay: Duration = .milliseconds(33)
    /// Ends the motion if the animation's completion never arrives. AppKit
    /// leaves an `animator()` change where it stands when the display sleeps
    /// mid-animation and drops its completion (`MotionInFlight`), and
    /// `animateTimed` has no `settleAtSleep` route out of that. A lost
    /// completion used to leave a collapsed panel visible at width 0; now it
    /// would also leave `isWidthAnimating` true, and with it every terminal in
    /// the window holding its grid report for good. The motion ends on its own
    /// shortly after it was due instead.
    let widthMotionWatchdog = DemandTimer(owner: "sidebar.width-motion-watchdog")
    /// How long past an animation's own duration the watchdog waits.
    static let widthMotionSlack: Duration = .milliseconds(500)
    /// The width slide, stepped on the window's motion clock (`startWidthMotion`), and the leg it is on.
    lazy var widthMotion = TimedProgress { [weak self] progress in self?.stepWidth(progress) }
    var widthLeg: WidthLeg?

    /// The window edge this sidebar sits on (`sidebar.side`, R109): the
    /// resize handle and the slide-out follow it.
    public var side: SidebarSide = .left {
        didSet { if side != oldValue { applySide() } }
    }
    /// The panel pins of each side (`applySide`).
    var sidePins: [SidebarSide: [NSLayoutConstraint]] = [:]
    /// The handle's pins (`mountHandle`), rebuilt when it moves or the band changes.
    var handleConstraints: [NSLayoutConstraint] = []
    /// The band the handle is pinned to now.
    var mountedBand: SidebarResizeBand?
    /// The pane reach used when the handle's line offset was last mounted. Card and flat styles
    /// share the same resize band, so the reach is tracked separately for style switches.
    // Internal because mountHandle() writes it from SidebarContainerView+Side.swift.
    var mountedPaneReach: CGFloat = 0

    /// Dragging the resize edge narrower than this hides the sidebar
    /// (there is no intermediate width below `Metrics.sidebarMinWidth`).
    public static var hideThreshold: CGFloat { Metrics.sidebarMinWidth / 2 }


    public init(model: SidebarModel) {
        self.model = model
        sidebarView = SidebarView(model: model)
        handle = SidebarResizeHandle(isLocked: { [weak model] in model?.isOnboardingLocked == true })
        targetWidth = model.displayWidth + (model.isFloating ? Self.floatInset : 0)
        targetCollapseMotion = SidebarTunables.collapseMotion.value
        widthCompletedGeneration = nil
        fadeCompletedGeneration = nil
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        clip.wantsLayer = true
        clip.layer?.masksToBounds = true
        for view in [clip, panel, sidebarView, handle] { view.translatesAutoresizingMaskIntoConstraints = false }
        panel.addSubview(sidebarView)
        clip.addSubview(panel)
        addSubview(clip)
        NSLayoutConstraint.activate([
            widthConstraint,
            panelWidth,
            sidebarView.leadingAnchor.constraint(equalTo: panel.leadingAnchor),
            sidebarView.trailingAnchor.constraint(equalTo: panel.trailingAnchor),
            sidebarView.topAnchor.constraint(equalTo: panel.topAnchor),
            sidebarView.bottomAnchor.constraint(equalTo: panel.bottomAnchor),
            clipLeading,
            clipTrailing,
            clip.topAnchor.constraint(equalTo: topAnchor),
            clip.bottomAnchor.constraint(equalTo: bottomAnchor),
            panelTop,
            panelBottom,
        ])
        setClipReach(paneReach, collapsed: isPanelCollapsed, animated: false)
        sidePins = Self.pins(panel: panel, clip: clip)
        NSLayoutConstraint.activate(sidePins[side] ?? [])
        mountHandle()
        SidebarHiddenState.apply(isPanelCollapsed, to: panel)
        syncHandleVisibility()
        handle.restingLineWidth = Metrics.sidebarBorderWidth
        handle.onDrag = { [weak self] phase in self?.handleDrag(phase) }
        mountRail()
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    nonisolated deinit {
        guard Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated {
            observation?.cancel()
        }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applySurfaceFill()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applySurfaceFill()
    }

    /// The handle follows into the new superview (`mountHandle`).
    override public func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil, handle.superview !== self {
            NSLayoutConstraint.deactivate(handleConstraints)
            handle.removeFromSuperview()
        }
    }

    override public func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        mountHandle()
    }

    // The handle sits in the superview, not under this view: it hides and fades with it here.
    override public func viewDidHide() {
        super.viewDidHide()
        syncHandleVisibility()
    }

    override public func viewDidUnhide() {
        super.viewDidUnhide()
        syncHandleVisibility()
    }

    override public var alphaValue: CGFloat {
        didSet { handle.alphaValue = alphaValue }
    }

    /// The handle shows while the sidebar is shown and this view is not hidden.
    func syncHandleVisibility() {
        SidebarHiddenState.apply(isPanelCollapsed || isFloatOverlay || isHiddenOrHasHiddenAncestor, to: handle)
    }

    /// The user's sidebar background (`appearance.surfaces.sidebar`, `Palette.surfaceOverride`), the rail's
    /// overlay surface, or the sidebar's dim over the window's backdrop (`SidebarStyle.surfaceDim`).
    func applySurfaceFill() {
        let fill = performWithTheme { (Palette.surfaceOverride(.sidebar) ?? railOverlayFill ?? SidebarStyle.surfaceDim)?.cgColor }
        // Floating, the card is the panel (inset from the window edges); the clip stays clear.
        clip.layer?.backgroundColor = isFloatOverlay ? nil : fill
    }

    // MARK: Public API

    /// Restores saved state without animating (window creation, relaunch).
    public func restore(width: CGFloat?, presentation: SidebarPresentation) {
        if let width { model.width = width }
        model.presentation = presentation
        animationGeneration += 1
        snap()
    }

    /// ``restore(width:presentation:)``, unless the sidebar already shows them (a launch window
    /// opened at the record's or the layout cache's sidebar): nothing snaps or redraws.
    public func restoreIfChanged(width: CGFloat?, presentation: SidebarPresentation) {
        guard let width, abs(model.width - width) < 0.5, model.presentation == presentation else {
            return restore(width: width, presentation: presentation)
        }
    }

    /// Starts inline rename of a workspace, showing the sidebar first when
    /// it is hidden (the rename field lives in the list).
    public func beginRename(workspace id: WorkspaceID) {
        revealForEditing()
        sidebarView.beginRename(workspace: id)
    }

    /// Starts inline rename of a group, showing the sidebar first when it
    /// is hidden.
    public func beginRename(group id: GroupID) {
        revealForEditing()
        sidebarView.beginRename(group: id)
    }

    /// Rename on the first group the sidebar lists (its editor), as that header's menu does; false with no group
    /// (`debug.overlay_open_bench`).
    public func beginRenameFirstGroup() -> Bool {
        let first = model.sections.lazy.flatMap(\.nodes).compactMap { node -> GroupID? in if case let .group(group) = node { group.id } else { nil } }.first
        guard let first else { return false }
        sidebarView.list.groupEditor.forgetLastClose()
        beginRename(group: first)
        return true
    }

    /// Turns the sidebar's edit mode on or off (`SidebarView+EditItems`), showing a hidden sidebar first.
    public func toggleEditingItems() {
        let on = !sidebarView.isEditingItems
        if on { revealForEditing() }
        sidebarView.setEditingItems(on)
    }

    /// Shows a hidden sidebar and lays its rows out now, so a rename field
    /// can attach to a row in the same turn. The width still animates.
    private func revealForEditing() {
        if model.style == .rail, !model.isHidden { revealRail() }
        // A floating sidebar edits where it floats (the float stays open while the edit holds it).
        if model.isFloating { return panel.layoutSubtreeIfNeeded() }
        guard model.isHidden else { return }
        model.presentation = .shown
        apply()
        panel.layoutSubtreeIfNeeded()
    }

    // MARK: Resize

    /// The width the live drag started from. The drag itself is in
    /// `SidebarContainerView+Resize`; a stored property cannot live there.
    var liveStartWidth: CGFloat = 0

    // MARK: Observation

    private func observe() {
        let model = model
        observation = Task { [weak self] in
            for await (_, _, defaultWidth, border, _, _) in ObservationStream({
                // The default width token is tracked so a settings change
                // resizes live. The collapse prototype is tracked here too,
                // so Debug Settings retargets an in-flight transition.
                ((model.presentation, model.style, model.isRailOpen, model.isFloating), model.width, Metrics.sidebarWidth, Metrics.sidebarBorderWidth,
                 SidebarTunables.collapseMotion.value, [Metrics.dividerHitWidth, Metrics.mainPaneGutter,
                                                        // The sidebar's dim follows its tunables and the chrome shade live.
                                                        CGFloat(SidebarTunables.surfaceDimDark.value), CGFloat(SidebarTunables.surfaceDimLight.value),
                                                        Metrics.mainPaneChromeShade(isDark: true), Metrics.mainPaneChromeShade(isDark: false)])
            }) {
                self?.handle.restingLineWidth = border
                if let self, self.resizeBand != self.mountedBand || self.paneReach != self.mountedPaneReach {
                    self.mountHandle()
                }
                self?.followDefaultWidth(defaultWidth)
                self?.syncRail()
                self?.apply()
                self?.applySurfaceFill()
            }
        }
    }

    /// The default width the container last saw (internal for tests).
    private(set) var lastDefaultWidth: CGFloat?

    /// When the default width changes (the setting or the density), an unresized sidebar adopts it;
    /// a width the person chose stays (``SidebarModel/followDefaultWidth(from:to:)``).
    private func followDefaultWidth(_ value: CGFloat) {
        defer { lastDefaultWidth = value }
        guard let last = lastDefaultWidth else { return }
        model.followDefaultWidth(from: last, to: value)
    }

    /// The width animation lays the sidebar out each frame and a hide ends
    /// it: views slide or hide under a still pointer, and hover follows
    /// (cx-3wu5). A refresh walks every hover target of the window, so while
    /// the width animates one runs every `hoverRefreshDelay` instead of every
    /// frame, and the landing runs the last one, so the settled geometry
    /// always decides which view is hovered.
    override public func layout() {
        super.layout()
        layoutFloatShadow()
        // Every frame of the width slide moves the panel: its titlebar row keeps clear of the band's edge.
        sidebarView.keepTitlebarControlsClearOfBand(originInWindow: panelOriginInWindow)
        guard isWidthAnimating else {
            refreshHover()
            return
        }
        hoverRefresh.scheduleIfIdle(after: Self.hoverRefreshDelay) { @MainActor [weak self] in self?.refreshHover() }
    }

    /// Sets every constraint and visibility for the model without animating.
    private func snap() {
        isFloatOverlay = model.isFloating
        targetWidth = floatTargetWidth
        targetCollapseMotion = SidebarTunables.collapseMotion.value
        widthMotion.stop()
        widthLeg = nil
        widthConstraint.constant = targetWidth
        panelWidth.constant = model.width + paneReach
        lastPaneReach = paneReach
        setClipReach(paneReach, collapsed: isPanelCollapsed, animated: false)
        SidebarHiddenState.apply(isPanelCollapsed, to: panel)
        panel.alphaValue = 1
        // A restore can change the float look, and with it the reach: remount so the band follows the
        // surface edge in this turn, not the observation's next one (as `apply()` does).
        if paneReach != mountedPaneReach || resizeBand != mountedBand { mountHandle() }
        syncHandleVisibility()
        syncRail()
        // A layout callback can start a newer width animation; that one owns the motion flag. Off screen (a window
        // being built at launch) nothing reads the frames before its first display lays it out once (startup-tti).
        let generation = animationGeneration
        if window?.isVisible == true { superview?.layoutSubtreeIfNeeded() } else { superview?.needsLayout = true }
        guard generation == animationGeneration else { return }
        isWidthAnimating = false
    }

    /// Animates to the model's presentation with the appear / disappear tokens (instant with
    /// Reduce Motion). Idempotent: a repeat call for the same target does
    /// nothing, so the observation and a synchronous caller can both run it.
    func apply() {
        // The float look comes with the float, and stays through its slide out (`finishCollapseIfReady`).
        if model.isFloating { isFloatOverlay = true } else if !model.isHidden { isFloatOverlay = false }
        let hidden = isPanelCollapsed
        let target = floatTargetWidth
        let collapseMotion = SidebarTunables.collapseMotion.value
        let reach = paneReach
        let reachChanged = reach != lastPaneReach
        lastPaneReach = reach
        panelWidth.constant = model.width + reach
        // A style switch can call apply synchronously before the observation task re-evaluates;
        // remount here so the divider line follows the new surface edge in that same turn.
        if reach != mountedPaneReach || resizeBand != mountedBand { mountHandle() }
        if reachChanged || (!isWidthAnimating && targetWidth == target) {
            setClipReach(reach, collapsed: hidden, animated: false)
        }
        syncHandleVisibility()
        if handle.isDragging, !hidden {
            targetWidth = target
            targetCollapseMotion = collapseMotion
            // A drag is the person's own frame-by-frame resize, not an animation.
            widthMotion.stop()
            widthLeg = nil
            isWidthAnimating = false
            widthConstraint.constant = target
            return
        }
        guard targetWidth != target || targetCollapseMotion != collapseMotion else { return }
        targetWidth = target
        targetCollapseMotion = collapseMotion
        let wasHidden = panel.isHidden
        if !hidden { SidebarHiddenState.apply(false, to: panel) }
        // Start transparent only when expanding from hidden; interrupting a collapse or resizing
        // while visible keeps the panel's current alpha. Slide keeps the opaque panel behavior.
        if !hidden, !collapseMotion.fadesPanel || wasHidden { panel.alphaValue = collapseMotion.fadesPanel ? 0 : 1 }
        animationGeneration += 1
        let generation = animationGeneration
        // With no animation at all (Reduce Motion, the gate off) the width lands
        // in this turn and the completion clears this again at once.
        isWidthAnimating = true
        armWidthMotionWatchdog(hidden ? .disappear : .appear)
        widthCompletedGeneration = nil
        fadeCompletedGeneration = collapseMotion.fadesPanel ? nil : generation
        // Only the constraints move, a frame at a time on the window's motion clock: descendants re-lay out each frame
        // at their real size, in the frame the panes' springs step. The tokens' timed equivalent (duration and curve),
        // as before; a toggle mid-slide starts from the constant on screen.
        startWidthMotion(to: target, reach: reach, collapsed: hidden, token: hidden ? .disappear : .appear, completion: { [weak self] in
            guard let self, generation == self.animationGeneration else { return }
            // Flush the final constraint layout before publishing settlement. Content and
            // terminal geometry must already be at the target when they hear the motion ended.
            self.superview?.layoutSubtreeIfNeeded()
            // A layout callback that retargeted the sidebar started a newer leg: leave its motion flag set.
            guard generation == self.animationGeneration else { return }
            self.widthCompletedGeneration = generation
            self.isWidthAnimating = false
            self.refreshHover()
            self.finishCollapseIfReady(generation: generation, hidden: hidden, fadesPanel: collapseMotion.fadesPanel)
        })

        // Keep the width's existing appear/disappear timing, but let the
        // prototype use the short fade tokens. This makes slideFade read as
        // a quick reveal over the structural slide instead of extending the
        // opacity animation to the sidebar's full travel time.
        if collapseMotion.fadesPanel {
            Motion.sidebar.animateTimed(hidden ? .fadeOut : .fadeIn, in: self, {
                panel.animator().alphaValue = hidden ? 0 : 1
            }, completion: { [weak self] in
                guard let self, generation == self.animationGeneration else { return }
                self.fadeCompletedGeneration = generation
                self.finishCollapseIfReady(generation: generation, hidden: hidden, fadesPanel: true)
            })
        }
    }

    /// Hides a collapsed panel only after each active leg reaches its target.
    /// Width normally finishes last; the explicit gate also keeps Reduce
    /// Motion's instant width snap from racing the short opacity fade.
    private func finishCollapseIfReady(generation: Int, hidden: Bool, fadesPanel: Bool) {
        guard hidden, generation == animationGeneration, isPanelCollapsed,
              widthCompletedGeneration == generation,
              !fadesPanel || fadeCompletedGeneration == generation else { return }
        panel.alphaValue = fadesPanel ? 0 : 1
        SidebarHiddenState.apply(true, to: panel)
        isFloatOverlay = false
        PointerHover.refresh(in: window)
    }
}
