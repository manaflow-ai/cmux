public import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import CmuxNextDesignTokens
import QuartzCore

/// A living wallpaper behind a window's content (``BackdropShader``): a `CAMetalLayer` drawn every
/// frame by ``BackdropShaderRenderer`` on its own queue, answering the pointer.
///
/// - The pointer: read each frame from the window (`mouseLocationOutsideOfEventStream`, so no
///   event is taken from the views above), eased toward, and its speed kept as an energy that
///   decays; the shader stirs, bends or pushes what is near it.
/// - A click anywhere in the window sends a ring out from where it lands (a local event monitor
///   that only looks, never consumes; four rings at most, the oldest replaced).
///
/// It moves on the same terms as a video wallpaper (``BackdropVideoView``): only while the window
/// is on screen, the screens awake, the session active, not in Low Power Mode, below a serious
/// thermal state and with looping motion allowed; otherwise it holds the frame it shows, and on
/// moving again eases its clock up from still over ``resumeRampSeconds`` (no motion onset). Frames
/// come from the window's ``FrameScheduler`` (no display link of its own): ``calmFramesPerSecond``
/// while nothing answers the pointer, up to ``maximumFramesPerSecond`` while the pointer moves it or
/// a ring is out, never above ``warmFramesPerSecond`` while the Mac is warm (``framesPerSecond``),
/// and one frame is encoded at a time: a slow GPU drops frames, never
/// queues them. The layer is drawn at one pixel per point: the shaders are soft fields, and a
/// Retina layer would cost four times the fill for nothing visible.
public final class BackdropShaderView: NSView {
    /// The shader drawn, nil when the wallpaper is no shader.
    public private(set) var shader: BackdropShader?
    /// Whether it draws the dark appearance's colors.
    public private(set) var dark = false
    /// The layer frames are presented in.
    public let metalLayer = CAMetalLayer()
    /// Tests: pins Reduce Motion, Low Power Mode or visibility for this view instead of the system's.
    public var reduceMotionOverride: Bool? { didSet { update() } }
    public var lowPowerOverride: Bool? { didSet { update() } }
    public var visibleOverride: Bool? { didSet { update() } }
    /// Tests: pins the thermal state for this view instead of the system's.
    public var thermalOverride: ProcessInfo.ThermalState? { didSet { update() } }
    /// Tests: the pointer in view coordinates, in place of the window's.
    public var pointerOverride: CGPoint?

    /// The most frames a second it draws: smooth, at a quarter of a 120 Hz display's work, while
    /// the pointer stirs it or a click's ring spreads.
    public static let maximumFramesPerSecond = 60.0
    /// The frames a second it draws while only its own slow drift moves: drift a few pixels a second
    /// reads as smooth at 24 to 30, and the clock runs
    /// on timestamps, so the drift's speed is the same at either rate. Half the GPU and wakeups of
    /// ``maximumFramesPerSecond`` for the hours a wallpaper spends behind typing.
    public static let calmFramesPerSecond = 30.0
    /// Energy under which the pointer no longer moves anything visibly.
    static let calmEnergy: Float = 0.01
    /// Seconds a click's ring lives in the shaders (`rings` in ``BackdropShaderSource``).
    static let ringSeconds: Float = 5
    /// The most frames a second while the Mac is warm (thermal state fair): half the work, so a
    /// background never helps push the Mac toward serious, where it stops (motion-backgrounds
    /// reading, pause rules: "Low Power Mode or thermal fair: drop" the frame rate).
    public static let warmFramesPerSecond = 30.0

    /// Seconds a start or a resume takes to ease the clock from still to full speed. Attention is
    /// caught by motion that starts, not motion already under way (Abrams and Christ 2003), so the
    /// wallpaper never jumps from a held frame to full speed.
    public static let resumeRampSeconds = 2.5
    /// Seconds without pointer movement, clicks, or shader changes before pausing the frame client
    /// (matching ``BackdropLiveView``'s 20 s idle hold). Pointer entry/motion, clicks, resizes,
    /// appearance flips, and sight changes wake it via events without polling.
    public static let idleHoldSeconds = 20.0

    private let renderer: BackdropShaderRenderer?
    private var frameClient: FrameClient?
    /// What the window's video wallpaper view watches (screens asleep, session inactive): the
    /// backdrop wires it in (`WindowMaterialView`) and calls ``sightChanged()`` on each change.
    var sight: (() -> (screensAsleep: Bool, sessionInactive: Bool))?
    private let clicks = BackdropClickMonitor()
    private var tracking: NSTrackingArea?
    private weak var followedSightWindow: NSWindow?
    /// Cached system and window sight state, refreshed on event callbacks instead of per display tick.
    private var cachedThermalState: ProcessInfo.ThermalState = .nominal
    private var cachedLowPower = false
    private var cachedWindowVisible = false
    private var cachedAnimatesLoops = true
    private var cachedSight = (screensAsleep: false, sessionInactive: false)
    private var hasCachedSightState = false
    /// The renderer's queue holds a frame; the next waits for it.
    private let inFlight = InFlightFrame()
    /// Whether the first drawn frame for the current shader has faded `metalLayer` in from opacity 0.
    private var fadedIn = false
    /// A held frame was asked for (a resize, an appearance flip) while one was being encoded: it is
    /// drawn when that one lands.
    private var stillPending = false
    /// The drawable's size in pixels: one per point. Main keeps it; the render queue sizes the
    /// layer's drawables to it, so only that queue touches the layer's drawable state.
    private(set) var pixelSize = CGSize(width: 1, height: 1)
    private var lastLayoutSize: CGSize = .zero
    private var uniforms = BackdropShaderUniforms()
    private var lastFrame: CFTimeInterval?
    private var sinceDrawn: Double = .infinity
    private var lastActivity: CFTimeInterval = 0
    private var idleHeld = false
    /// The most frames a second the Mac's heat allows now, set on each ``update(redraw:)`` (a thermal
    /// change calls it): ``warmFramesPerSecond`` while warm, else ``maximumFramesPerSecond``.
    public private(set) var ceilingFramesPerSecond = BackdropShaderView.maximumFramesPerSecond
    private var lastPointer: CGPoint?
    private var nextRing = 0
    /// Whether the frame client was last told to move, and the seconds of clock since it began to.
    private var moving = false
    private var sinceResumed: Double = .infinity
    /// Frames presented (tests, `debug.themes`).
    public var framesDrawn: Int { inFlight.drawnCount }

    public init(frame frameRect: NSRect, renderer: BackdropShaderRenderer?) {
        self.renderer = renderer
        super.init(frame: frameRect)
        wantsLayer = true
        metalLayer.device = renderer?.device
        metalLayer.pixelFormat = BackdropShaderRenderer.pixelFormat
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.contentsScale = 1
        metalLayer.maximumDrawableCount = 2
        metalLayer.allowsNextDrawableTimeout = true
        metalLayer.contentsGravity = .resize
        metalLayer.opacity = 0
        // Follows the view's size with no layout pass; layout() still sizes the drawable.
        metalLayer.frame = bounds
        metalLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(metalLayer)
        isHidden = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public func hitTest(_ point: NSPoint) -> NSView? { nil }

    override public func layout() {
        super.layout()
        let resized = bounds.size != lastLayoutSize
        lastLayoutSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.frame = bounds
        syncDrawableSize()
        CATransaction.commit()
        // A resized window that is holding still redraws its frame at the new size.
        if !moves {
            drawStill()
        } else if idleHeld, resized {
            noteActivity()
        }
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateTracking()
    }

    private func updateTracking() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
        guard shader != nil, window != nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override public func mouseMoved(with event: NSEvent) { noteActivity() }
    override public func mouseEntered(with event: NSEvent) { noteActivity() }

    private func noteActivity() {
        lastActivity = CACurrentMediaTime()
        guard idleHeld else { return }
        idleHeld = false
        update()
    }

    /// One drawable pixel per point of the view.
    private func syncDrawableSize() {
        let size = CGSize(width: max(bounds.width.rounded(), 1), height: max(bounds.height.rounded(), 1))
        pixelSize = size
    }

    /// Shows `shader` in the light or `dark` colors (nil: none). The same shader keeps its clock.
    public func show(_ shader: BackdropShader?, dark: Bool) {
        let changed = shader != self.shader
        self.dark = dark
        uniforms.dark = dark ? 1 : 0
        lastActivity = CACurrentMediaTime()
        idleHeld = false
        guard changed else { return update(redraw: true) }
        self.shader = shader
        uniforms.time = shader?.startTime ?? 0
        uniforms.rings = (.zero, .zero, .zero, .zero)
        uniforms.energy = 0
        lastPointer = nil
        fadedIn = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metalLayer.opacity = 0
        CATransaction.commit()
        syncDrawableSize()
        isHidden = shader == nil
        updateTracking()
        update(redraw: true)
    }

    private func refreshSightState() {
        cachedThermalState = ProcessInfo.processInfo.thermalState
        cachedLowPower = LowPowerMode.system.isEnabled
        cachedAnimatesLoops = Motion.panes.animatesLoops
        cachedWindowVisible = window.map {
            $0.occlusionState.contains(.visible) && !$0.isMiniaturized && !NSApp.isHidden
        } ?? false
        cachedSight = sight?() ?? (screensAsleep: false, sessionInactive: false)
        hasCachedSightState = true
    }

    /// Whether the shader moves now: shown, seen and allowed to.
    public var moves: Bool {
        let lowPower = lowPowerOverride ?? (hasCachedSightState ? cachedLowPower : LowPowerMode.system.isEnabled)
        let reduced = reduceMotionOverride ?? !(hasCachedSightState ? cachedAnimatesLoops : Motion.panes.animatesLoops)
        let hot = thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        return onScreen && !lowPower && !hot && !reduced
    }

    private var thermalState: ProcessInfo.ThermalState {
        thermalOverride ?? (hasCachedSightState ? cachedThermalState : ProcessInfo.processInfo.thermalState)
    }

    /// Shown in a window that is on screen, with the screens awake and the session active.
    private var onScreen: Bool {
        guard shader != nil, !isHidden, renderer != nil, let window else { return false }
        let visible = visibleOverride ?? (hasCachedSightState
            ? cachedWindowVisible
            : (window.occlusionState.contains(.visible) && !window.isMiniaturized && !NSApp.isHidden))
        let state = hasCachedSightState ? cachedSight : (sight?() ?? (screensAsleep: false, sessionInactive: false))
        return visible && !state.screensAsleep && !state.sessionInactive
    }

    private func update(redraw: Bool = false) {
        refreshSightState()
        ceilingFramesPerSecond = thermalState == .fair ? Self.warmFramesPerSecond : Self.maximumFramesPerSecond
        if moves {
            clicks.start(in: self)
            if idleHeld {
                moving = false
                frameClient?.deactivate()
                if redraw || framesDrawn == 0 { drawStill() }
            } else {
                if !moving {
                    resumed()
                    sinceDrawn = .infinity
                    lastActivity = CACurrentMediaTime()
                }
                stillPending = false
                moving = true
                if frameClient == nil {
                    frameClient = FrameClient(owner: "backdrop-shader", view: self) { [weak self] tick in
                        self?.tick(tick) ?? false
                    }
                }
                lastFrame = nil
                frameClient?.activate()
            }
        } else {
            moving = false
            idleHeld = false
            frameClient?.deactivate()
            clicks.stop()
            if redraw || framesDrawn == 0 { drawStill() }
        }
    }

    /// One display frame: throttle ticks without polling system state or cursor position, advancing
    /// and drawing only when a frame is due, and releasing the frame client after ``idleHoldSeconds``
    /// of calm inactivity.
    private func tick(_ tick: FrameTick) -> Bool {
        guard moving else { return false }
        let step = lastFrame.map { min(max(tick.targetTimestamp - $0, 0), FrameScheduler.catchUpLimit) } ?? tick.frameElapsed
        lastFrame = tick.targetTimestamp
        sinceDrawn += step
        guard sinceDrawn >= 1 / framesPerSecond - 0.002 else { return true }
        let drawnElapsed = sinceDrawn.isFinite ? min(sinceDrawn, FrameScheduler.catchUpLimit) : step
        sinceDrawn = 0
        advance(by: drawnElapsed)
        if lively {
            lastActivity = tick.targetTimestamp
        } else if fadedIn, tick.targetTimestamp - lastActivity >= Self.idleHoldSeconds {
            idleHeld = true
            moving = false
            return false
        }
        draw()
        return true
    }

    /// Steps the clock, eases the shown pointer toward the real one, and lets the energy decay.
    func advance(by elapsed: Double) {
        uniforms.time += Float(elapsed * resumePace(over: elapsed))
        guard let pointer = pointerOverride ?? windowPointer() else { return }
        let target = SIMD2(Float(pointer.x * drawableScale.width), Float(pointer.y * drawableScale.height))
        let previous = lastPointer.map { SIMD2(Float($0.x * drawableScale.width), Float($0.y * drawableScale.height)) } ?? target
        lastPointer = pointer
        uniforms.pointer = target
        if uniforms.mouse == .zero { uniforms.mouse = target }
        let ease = Float(1 - exp(-elapsed * 9))
        uniforms.mouse += (target - uniforms.mouse) * ease
        let step = target - previous
        let speed = elapsed > 0 ? (step * step).sum().squareRoot() / Float(elapsed) : 0
        let short = Float(max(min(pixelSize.width, pixelSize.height), 1))
        // About a screen's short side a second fills the energy; it falls by half in ~0.35 s.
        uniforms.energy = min(1, uniforms.energy * Float(exp(-elapsed * 2)) + speed / short * Float(elapsed) * 3)
    }

    /// The rate frames are drawn at now: the full rate while the pointer is answered (its energy, the
    /// shown pointer still easing toward the real one, a live ring), else the calm rate; never above
    /// the heat's ``ceilingFramesPerSecond``.
    public var framesPerSecond: Double {
        min(ceilingFramesPerSecond, lively ? Self.maximumFramesPerSecond : Self.calmFramesPerSecond)
    }

    /// Whether the pointer or a click moves the picture now.
    private var lively: Bool {
        if uniforms.energy > Self.calmEnergy { return true }
        if let pointer = lastPointer {
            let target = SIMD2(Float(pointer.x * drawableScale.width), Float(pointer.y * drawableScale.height))
            let gap = target - uniforms.mouse
            if (gap * gap).sum() > 0.25 { return true }
        }
        let (a, b, c, d) = uniforms.rings, now = uniforms.time
        func live(_ r: SIMD4<Float>) -> Bool { r.w > 0.5 && now - r.z < Self.ringSeconds }
        return live(a) || live(b) || live(c) || live(d)
    }

    /// The motion starts again from the frame it held: the clock eases up from still.
    func resumed() { sinceResumed = 0 }

    /// The clock's mean speed (0 to 1) over the next `elapsed` seconds of a resume: a smoothstep
    /// over ``resumeRampSeconds``, averaged at both ends of the step.
    private func resumePace(over elapsed: Double) -> Double {
        guard sinceResumed < Self.resumeRampSeconds else { return 1 }
        func pace(_ t: Double) -> Double {
            let x = min(max(t / Self.resumeRampSeconds, 0), 1)
            return x * x * (3 - 2 * x)
        }
        let start = pace(sinceResumed)
        sinceResumed += elapsed
        return (start + pace(sinceResumed)) / 2
    }

    /// The window's pointer in this view's coordinates (outside the view too: the field falls off).
    private func windowPointer() -> CGPoint? {
        guard let window else { return nil }
        return convert(window.mouseLocationOutsideOfEventStream, from: nil)
    }

    /// Drawable pixels per point on each axis.
    private var drawableScale: CGSize {
        let drawable = pixelSize
        return CGSize(width: bounds.width > 0 && drawable.width > 0 ? drawable.width / bounds.width : 1,
                      height: bounds.height > 0 && drawable.height > 0 ? drawable.height / bounds.height : 1)
    }

    /// Sends a ring out from `point` (view coordinates) at the shader's current time.
    public func ring(at point: CGPoint) {
        let ring = SIMD4(Float(point.x * drawableScale.width), Float(point.y * drawableScale.height), uniforms.time, 1)
        uniforms.setRing(ring, at: nextRing)
        nextRing = (nextRing + 1) & 3
        uniforms.energy = min(1, uniforms.energy + 0.3)
        noteActivity()
    }

    /// The uniforms the next frame draws with (tests).
    var currentUniforms: BackdropShaderUniforms { uniforms }

    private func drawStill() {
        guard shader != nil, !isHidden, window != nil else { return }
        if lastPointer == nil, let pointer = pointerOverride ?? windowPointer() {
            lastPointer = pointer
            uniforms.mouse = SIMD2(Float(pointer.x * drawableScale.width), Float(pointer.y * drawableScale.height))
            uniforms.pointer = uniforms.mouse
        }
        if !draw() {
            if inFlight.requestNotifyIfBusy() {
                stillPending = true
            } else if !draw() {
                stillPending = true
                _ = inFlight.requestNotifyIfBusy()
            }
        }
    }

    /// Hands one frame to the renderer's queue; false while the last is still being encoded.
    @discardableResult
    private func draw() -> Bool {
        guard let shader, let renderer else { return true }
        guard inFlight.begin(notify: !fadedIn || stillPending) else { return false }
        var next = uniforms
        next.resolution = SIMD2(Float(pixelSize.width), Float(pixelSize.height))
        let frame = next, target = BackdropShaderTarget(layer: metalLayer), inFlight = self.inFlight
        renderer.queue.async {
            let drawn = renderer.draw(shader, uniforms: frame, into: target)
            if inFlight.end(drawn: drawn) {
                MainDelivery().run { [weak self] in self?.frameEnded(drawn: drawn) }
            }
        }
        return true
    }

    /// A frame left the render queue (only called while fading in or draining a pending still):
    /// fade the first one in over the poster, and draw a held frame that was asked for meanwhile.
    private func frameEnded(drawn: Bool) {
        if stillPending {
            stillPending = false
            if !moving {
                drawStill()
                return
            }
        }
        guard drawn, !fadedIn else { return }
        guard metalLayer.opacity == 0, window != nil, shader != nil else {
            fadedIn = metalLayer.opacity > 0
            return
        }
        fadedIn = true
        Motion.panes.set(metalLayer, "opacity", to: Float(1), fade: .fadeIn, from: Float(0))
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let previous = followedSightWindow {
            FrameScheduler.unfollowSight(of: previous, owner: self)
            followedSightWindow = nil
        }
        moving = false
        frameClient?.deactivate()
        frameClient = nil
        updateTracking()
        guard let window else {
            cachedWindowVisible = false
            hasCachedSightState = false
            idleHeld = false
            return clicks.stop()
        }
        // Standalone views without WindowMaterialView's shared sight callback follow FrameScheduler's single occlusion observer.
        if sight == nil {
            followedSightWindow = window
            FrameScheduler.followSight(of: window, owner: self) { [weak self] in self?.sightChanged() }
        }
        lastActivity = CACurrentMediaTime()
        idleHeld = false
        update(redraw: true)
    }

    override public var isHidden: Bool {
        didSet { if isHidden != oldValue { update() } }
    }

    /// The window's visibility, the power or heat, or the motion settings changed (told by the
    /// video wallpaper view's observers, `WindowMaterialView`): move or hold.
    public func sightChanged(closing: Bool = false) {
        guard !closing else {
            moving = false
            idleHeld = false
            frameClient?.deactivate()
            return clicks.stop()
        }
        update()
    }
}

/// Sends a ring out from each click in a living wallpaper's window: a local event monitor that only
/// looks and never consumes the event.
@MainActor
final class BackdropClickMonitor {
    private var monitor: Any?

    /// Watches clicks in `view`'s window while it moves.
    func start(in view: BackdropShaderView) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak view] event in
            let target = event.window.map(ObjectIdentifier.init), location = event.locationInWindow
            // main-proof: AppKit calls local event monitors on the main thread, in its event dispatch.
            MainActor.assumeIsolated {
                guard let view, let window = view.window, target == ObjectIdentifier(window) else { return }
                view.ring(at: view.convert(location, from: nil))
            }
            return event
        }
    }

    func stop() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
    }
}

/// The layer a frame is drawn into, carried to the renderer's queue. Only the renderer's serial
/// queue draws into or sizes this layer, one frame at a time (InFlightFrame); main sets only its
/// frame, opacity and place, under CATransaction.
// crash-allow: the layer's drawable state is touched only on the renderer's serial queue (see above)
nonisolated struct BackdropShaderTarget: @unchecked Sendable {
    let layer: CAMetalLayer
}

/// Whether a frame is on the renderer's queue: claimed on main, cleared on the queue.
private nonisolated final class InFlightFrame: Sendable {
    private struct State {
        var busy = false
        var notify = false
        var drawnCount = 0
    }

    // carve-out: main claims the slot synchronously in its frame tick and the render queue clears it;
    // an actor would make the claim an await and let two frames in.
    private let state = Mutex(State())

    var drawnCount: Int {
        state.withLock { $0.drawnCount }
    }

    /// Claims the slot; false while a frame is still being encoded.
    func begin(notify: Bool) -> Bool {
        state.withLock { state in
            guard !state.busy else { return false }
            state.busy = true
            state.notify = notify
            return true
        }
    }

    /// Asks the in-flight frame to notify main when it completes; false if no frame is in flight.
    func requestNotifyIfBusy() -> Bool {
        state.withLock { state in
            guard state.busy else { return false }
            state.notify = true
            return true
        }
    }

    /// Releases the slot, records whether a frame drew, and returns whether main asked to be notified.
    func end(drawn: Bool) -> Bool {
        state.withLock { state in
            if drawn { state.drawnCount += 1 }
            let shouldNotify = state.notify
            state.busy = false
            state.notify = false
            return shouldNotify
        }
    }
}
