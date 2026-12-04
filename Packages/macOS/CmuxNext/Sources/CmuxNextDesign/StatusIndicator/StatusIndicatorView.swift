public import AppKit
import CmuxNextCompat
public import CmuxNextDesignTokens

/// `StatusIndicatorLayer` in an NSView, for view-based hosts (sidebar rows,
/// group headers, section items, Home, pane headers). Follows the shared
/// config live, resolves colors in its theme scope, and stops animating
/// while its window is occluded, off screen or under Reduce Motion.
public final class StatusIndicatorView: NSView, StatusIndicatorConfigClient {
    public let indicator = StatusIndicatorLayer()
    public private(set) var state: StatusIndicatorState = .idle
    /// The reporter's style hint (`cmux status set --style`); nil uses the
    /// setting.
    public private(set) var styleHint: StatusIndicatorStyle?

    private var _isWindowVisible = true

    /// Whether the window is on screen and not fully covered. Hosts that
    /// already track occlusion (the sidebar list) set it; otherwise the view
    /// reads it when it moves to a window.
    public var isWindowVisible: Bool {
        get { _isWindowVisible }
        set {
            guard newValue != _isWindowVisible else { return }
            _isWindowVisible = newValue
            refresh()
        }
    }

    /// Whether the view follows its own window's occlusion (chrome spinners whose host tracks
    /// none, `spinner()`). Off for hosts that set `isWindowVisible` themselves (the sidebar list).
    public var tracksWindowOcclusion = false {
        didSet { if tracksWindowOcclusion != oldValue { observeOcclusion() } }
    }

    /// Draws at the host's size whatever `appearance.statusIndicator.scale` says (chrome spinners
    /// sized to their slot); the color still follows the setting.
    public var ignoresScaleSetting = false {
        didSet { if ignoresScaleSetting != oldValue { refresh() } }
    }

    /// Draws unread, needs attention and errors in the system blue, orange and red
    /// (``StatusIndicatorLayer/Colors/status(loading:)``) instead of the theme's: the sidebar's
    /// rows and headers (Lawrence msg 11983).
    public var usesStatusColors = false {
        didSet { if usesStatusColors != oldValue { needsDisplay = true } }
    }

    /// Optional host-resolved identity ink. Changes only the spinner, never status colours.
    public var spinnerColor: NSColor? {
        didSet { if spinnerColor != oldValue { needsDisplay = true } }
    }

    /// The diameter a dot glyph paints, centered in the view whatever its size
    /// (``StatusIndicatorLayer/dotDiameter``); nil paints it at its share of the view.
    public var dotDiameter: CGFloat? {
        get { indicator.dotDiameter }
        set { indicator.dotDiameter = newValue }
    }

    /// Where it hears of its window's occlusion (tests post to their own).
    public var notificationCenter: NotificationCenter = .default {
        didSet {
            guard notificationCenter !== oldValue else { return }
            stopObservingOcclusion()
            observeOcclusion()
        }
    }

    private var occlusionObserver: MainActorObservation?
    private weak var observedWindow: NSWindow?
    private var isRegisteredWithShared = false
    /// Shared appearance snapshot captured when unregistering under a hidden ancestor so unhiding
    /// catches up only if a resync or config change actually occurred while parked.
    private var pausedSharedState: (resyncEpoch: UInt64, config: StatusIndicatorConfig)?

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(indicator.layer)
        indicator.hostIsFlipped = isFlipped
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated public override var wantsUpdateLayer: Bool { true }

    /// A look's particles glyph (``SidebarRowGlyph``), played in the loading glyph's place while the
    /// state is loading; nil draws the indicator as configured.
    public private(set) var glyph: SidebarRowGlyph?
    /// The view that plays ``glyph`` (``StatusIndicatorAppearance/glyphPlayer``), made the first time one plays.
    private var glyphPlayer: (any SidebarRowGlyphPlayer)?

    /// Show `state`, drawn in `style` (nil: the configured style), or as `glyph` while it loads.
    public func configure(_ state: StatusIndicatorState, style: StatusIndicatorStyle? = nil, glyph: SidebarRowGlyph? = nil) {
        guard state != self.state || style != styleHint || glyph != self.glyph || indicator.plan == .hidden && state.isVisible else { return }
        self.state = state
        styleHint = style
        self.glyph = glyph
        refresh()
    }

    /// Plays ``glyph`` instead of the loading glyph while the state loads (busy or working, with a
    /// loading glyph to replace), else hands the cell back to the indicator.
    private func refreshGlyph(_ plan: StatusIndicatorPlan, animates: Bool) {
        let loading: Bool = switch state {
        case .busy, .working: plan.glyph != .none
        case .idle, .paused, .waiting, .error, .success: false
        }
        guard let glyph, loading, let make = StatusIndicatorAppearance.shared.glyphPlayer else {
            indicator.layer.isHidden = false
            glyphPlayer?.play(nil, animates: false)
            glyphPlayer?.view.isHidden = true
            return
        }
        let player = glyphPlayer ?? make()
        if glyphPlayer == nil {
            glyphPlayer = player
            player.view.frame = bounds
            player.view.autoresizingMask = [.width, .height]
            addSubview(player.view)
        }
        indicator.layer.isHidden = true
        player.view.isHidden = false
        player.play(glyph, animates: animates)
    }

    /// Plays the one-shot settle on the glyph just shown (``StatusIndicatorLayer/playSettle()``):
    /// the host calls it on a state transition only (a row's work finished). Nothing plays while
    /// the view is out of a window, hidden (its own flag or an ancestor's) or its window is not
    /// visible (occluded, minimized, another Space): the glyph is already in its end state, so a
    /// skipped settle leaves nothing to catch up.
    public func settle() {
        guard let window, window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor else { return }
        indicator.playSettle()
    }

    /// Whether `state` would draw anything with the current config (hosts
    /// reserve layout space only then).
    public var showsGlyph: Bool { indicator.plan.glyph != .none }

    public func statusIndicatorConfigDidChange(_ config: StatusIndicatorConfig) {
        refresh()
        needsDisplay = true
        // The static look can show or hide the mark; the host lays out again.
        superview?.needsLayout = true
    }

    /// A resync arrived while the view was out of a window or hidden (its own flag or an
    /// ancestor's: a parked workspace, a collapsed group); it runs when the view shows again.
    private var owesResync = false

    /// Marks a deferred resync while the view is hidden or unmounted.
    func markOwesResync() {
        owesResync = true
    }

    /// Resyncs using the caller's per-window cached `windowVisible` flag, avoiding repeated
    /// `NSWindow.occlusionState` reads and double `refresh()` calls during a bulk resync pass.
    func resync(windowVisible: Bool) {
        guard window != nil, !isHidden, !isHiddenOrHasHiddenAncestor else {
            owesResync = true
            return
        }
        owesResync = false
        StatusIndicatorAppearance.resyncs &+= 1
        _isWindowVisible = windowVisible
        refresh(windowVisible: windowVisible)
    }

    /// Checks the indicator again (the app came back, a window became main, the Mac woke). Only
    /// an indicator on screen does the work now: an activation costs what shows, not every row
    /// and tab of the session (user 2026-10-21, Cmd-Tab lag with many workspaces).
    public func statusIndicatorResync() {
        guard let window, !isHidden, !isHiddenOrHasHiddenAncestor else {
            owesResync = true
            return
        }
        resync(windowVisible: window.occlusionState.contains(.visible))
    }

    /// An ancestor was hidden at the last refresh (a parked pane or workspace, a collapsed group), so
    /// the loop was left off; showing it again starts the loop.
    private var hiddenByAncestor = false

    private var ancestorIsHidden: Bool { superview?.isHiddenOrHasHiddenAncestor == true }

    /// Keeps unmounted views and visible-glyph views parked under a hidden ancestor out of the
    /// shared broadcast table; AppKit delivers `viewDidMoveToWindow()` on mount and `viewDidUnhide()`
    /// when a hidden ancestor clears on a view whose own `isHidden` is false.
    private func syncSharedRegistration() {
        let shared = StatusIndicatorAppearance.shared
        let shouldRegister = window != nil && !(ancestorIsHidden && !isHidden)
        if shouldRegister {
            pausedSharedState = nil
            if !isRegisteredWithShared {
                shared.register(self)
                isRegisteredWithShared = true
            }
        } else {
            if isRegisteredWithShared {
                shared.unregister(self)
                isRegisteredWithShared = false
            }
            if window != nil {
                if pausedSharedState == nil {
                    pausedSharedState = (shared.resyncEpoch, shared.config)
                }
            } else {
                pausedSharedState = nil
            }
        }
    }

    /// An ancestor hid this view: its loop stops. Hosts that push `isWindowVisible` (the sidebar list,
    /// the tab strip) already stop theirs; this covers an indicator inside a pane (the agent pane's
    /// loading mark), which is hidden in place when its tab or workspace parks (hq#3716). Only a view
    /// with a running loop does any work, so parking a workspace costs its spinning indicators alone.
    public override func viewDidHide() {
        super.viewDidHide()
        if indicator.runningAnimation != nil, ancestorIsHidden { refresh() }
        syncSharedRegistration()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        let paused = pausedSharedState
        if window != nil, !ancestorIsHidden {
            pausedSharedState = nil
            syncSharedRegistration()
        }
        let shared = StatusIndicatorAppearance.shared
        let missedResync = paused.map { $0.resyncEpoch != shared.resyncEpoch } ?? false
        let missedConfig = paused.map { $0.config != shared.config } ?? false
        if (owesResync || missedResync), !isHiddenOrHasHiddenAncestor {
            statusIndicatorResync()
            if missedConfig { superview?.needsLayout = true }
        } else if missedConfig {
            statusIndicatorConfigDidChange(shared.config)
        } else if hiddenByAncestor, !ancestorIsHidden {
            refresh()
        }
    }

    private func refresh(windowVisible: Bool? = nil) {
        let sharedConfig = StatusIndicatorAppearance.shared.config
        var config = sharedConfig
        if ignoresScaleSetting { config.settings.scale = 1 }
        // A host's hidden flag that went stale (its "visible" notice missed this row) cannot keep a
        // row on a visible window still: the window's own state wins when it says visible.
        let visible = _isWindowVisible || (windowVisible ?? (window?.occlusionState.contains(.visible) == true))
        // The view's own isHidden follows its glyph (below); only an ancestor's hides it from view.
        hiddenByAncestor = ancestorIsHidden
        let animates = window != nil && visible && !hiddenByAncestor && config.animatesLoops
        let plan = StatusIndicatorPlan.make(state, style: config.style(hint: styleHint), animates: animates, set: config.iconSet,
                                            isStatic: config.isStatic, staticShapes: config.staticShapes,
                                            working: config.workingLook)
        let showed = showsGlyph
        nameState()
        indicator.apply(plan, config: config)
        refreshGlyph(plan, animates: animates)
        isHidden = plan.glyph == .none
        if pausedSharedState != nil { pausedSharedState?.config = sharedConfig }
        syncSharedRegistration()
        // The host reserves trailing space only for a visible glyph.
        if showed != showsGlyph { superview?.needsLayout = true }
        needsLayout = true
        needsDisplay = true
    }

    public override func layout() {
        super.layout()
        indicator.contentsScale = window?.backingScaleFactor ?? 2
        if indicator.frame == bounds { indicator.relayout() } else { indicator.frame = bounds }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    public override func updateLayer() {
        performWithTheme {
            let loading = StatusIndicatorAppearance.shared.config.settings.color
            var colors: StatusIndicatorLayer.Colors = usesStatusColors ? .status(loading: loading) : .current(loading: loading)
            if let spinnerColor { colors.spinner = spinnerColor.cgColor }
            indicator.colors = colors
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        owesResync = false
        pausedSharedState = nil
        observeOcclusion()
        if let window {
            let visible = window.occlusionState.contains(.visible)
            _isWindowVisible = visible
            refresh(windowVisible: visible)
        } else {
            refresh(windowVisible: false)
        }
    }

    /// Watches the current window's occlusion while `tracksWindowOcclusion` is on; a window that
    /// shows after the view moved into it starts the animation.
    private func observeOcclusion() {
        let target = tracksWindowOcclusion ? window : nil
        guard observedWindow !== target || (target != nil) != (occlusionObserver != nil) else { return }
        stopObservingOcclusion()
        observedWindow = target
        guard let target else { return }
        let token = MainActorObservation(NSWindow.didChangeOcclusionStateNotification, object: target, center: notificationCenter) { [weak self] in
            guard let self, let window = self.window else { return }
            let visible = window.occlusionState.contains(.visible)
            guard self._isWindowVisible != visible else { return }
            self._isWindowVisible = visible
            self.refresh(windowVisible: visible)
        }
        occlusionObserver = token
    }

    private func stopObservingOcclusion() {
        occlusionObserver = nil
    }
}
