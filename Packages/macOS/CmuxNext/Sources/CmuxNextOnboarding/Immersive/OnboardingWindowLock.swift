public import AppKit
import CmuxNextDesign

/// Shared window-lock policy for every immersive onboarding window (the stage overlays, backdrop,
/// blockers, coachmark, launch curtain, calculator demo, and the featured cmux app window).
///
/// Prevents movement, resizing, tiling, Stage Manager regrouping, and Mission Control / Expose
/// dragging while allowing the user to switch to another Desktop Space without hiding cmux.
@MainActor
enum OnboardingWindowLock {
    /// Collection behavior applied to every onboarding window:
    /// - `.fullScreenAuxiliary`: stays anchored without spawning a native full-screen Space of its own.
    /// - `.stationary`: Mission Control and App Expose leave the window pinned in place instead of lifting it into draggable tiles.
    /// - `.ignoresCycle`: skipped by Cmd+` window cycling.
    /// - `.fullScreenDisallowsTiling`: blocks Split View and macOS Window Tiling (Left/Right/Fill).
    static let collectionBehavior: NSWindow.CollectionBehavior = [
        .fullScreenAuxiliary,
        .stationary,
        .ignoresCycle,
        .fullScreenDisallowsTiling,
    ]

    static func frameDiffers(_ lhs: NSRect, _ rhs: NSRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(lhs.minX - rhs.minX) > tolerance
            || abs(lhs.minY - rhs.minY) > tolerance
            || abs(lhs.width - rhs.width) > tolerance
            || abs(lhs.height - rhs.height) > tolerance
    }

    static func applyStaticLock(to window: NSWindow) {
        if window.isMovable { window.isMovable = false }
        if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
        if window.collectionBehavior != collectionBehavior {
            window.collectionBehavior = collectionBehavior
        }
    }

    /// True when keyboard focus sits in a non-onboarding window (e.g., a second cmux window on
    /// another display or an auxiliary dialog/panel), so onboarding's action lock does not block it.
    static func allowsExternalWindowAction(featuredWindow: NSWindow?) -> Bool {
        guard let key = NSApp.keyWindow else { return false }
        return !(key is ImmersiveStageWindow) && key !== featuredWindow
    }
}

/// Coordinates Space-transition and system/display wake callbacks for onboarding window locking
/// by reusing the existing shared design-layer observers (zero additional NotificationCenter sites).
@MainActor
final class OnboardingWindowLockMonitor {
    private var spaceToken: UUID?
    private var wakeToken: UUID?
    private var settleTask: Task<Void, Never>?

    func start(
        onSpaceTransition: @escaping @MainActor () -> Void,
        onSystemWake: @escaping @MainActor () -> Void
    ) {
        stop()

        spaceToken = BackdropImageStore.shared.desktop.addActiveSpaceChangeListener { [weak self] in
            onSpaceTransition()
            self?.scheduleSettleEnforcement(onSpaceTransition)
        }

        wakeToken = StatusIndicatorAppearance.shared.addWorkspaceWakeListener { [weak self] in
            onSystemWake()
            self?.scheduleSettleEnforcement(onSystemWake)
        }
    }

    func stop() {
        settleTask?.cancel()
        settleTask = nil
        if let token = spaceToken {
            BackdropImageStore.shared.desktop.removeActiveSpaceChangeListener(token)
            spaceToken = nil
        }
        if let token = wakeToken {
            StatusIndicatorAppearance.shared.removeWorkspaceWakeListener(token)
            wakeToken = nil
        }
    }

    private func scheduleSettleEnforcement(_ enforce: @escaping @MainActor () -> Void) {
        settleTask?.cancel()
        settleTask = Task {
            await OnboardingClock.pause(milliseconds: 180, reason: "mission-control-space-settle")
            guard !Task.isCancelled else { return }
            enforce()
        }
    }
}

/// Immovable borderless window used for every onboarding stage surface (backdrop, overlay, Tour HUDs,
/// spotlight shield, click blockers, coachmark, launch curtain, and calculator demo).
///
/// Rejects external drag, resize, zoom, minimize, fullscreen, and frame mutations before WindowServer
/// sees them; only `setLockedFrame(_:display:)` updates geometry.
final class ImmersiveStageWindow: NSWindow {
    @MainActor
    private final class LockDelegate: NSObject, NSWindowDelegate {
        weak var owner: ImmersiveStageWindow?
        func windowDidMove(_ notification: Notification) { owner?.handleDelegateGeometryEvent() }
        func windowDidResize(_ notification: Notification) { owner?.handleDelegateGeometryEvent() }
        func windowDidChangeScreen(_ notification: Notification) { owner?.handleDelegateGeometryEvent() }
        func windowDidMiniaturize(_ notification: Notification) { owner?.handleDelegateGeometryEvent() }
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            owner?.onCloseRequest?()
            return false
        }
    }

    var acceptsKey: Bool
    var onResignKey: (@MainActor () -> Void)?
    /// Set by the hand-off while it runs: a stage window taking key is the person back on onboarding.
    var onBecomeKey: (@MainActor () -> Void)?
    /// Invoked when AppKit reports an external move, resize, screen change, or miniaturize on this window.
    var onGeometryViolation: (@MainActor () -> Void)?
    /// The windowed stage's own window (`locksGeometry` false): the person moved or resized it.
    var onStageGeometryChange: (@MainActor () -> Void)?
    /// The windowed stage's close button: onboarding decides (it skips), the window never closes itself.
    var onCloseRequest: (@MainActor () -> Void)?
    private let lockDelegate = LockDelegate()
    private(set) var lockedFrame: NSRect
    private var programmaticFrameDepth = 0
    private var isLockArmed = false

    init(
        contentRect: NSRect,
        styleMask: NSWindow.StyleMask,
        backing: NSWindow.BackingStoreType,
        defer flag: Bool,
        acceptsKey: Bool,
        locksGeometry: Bool = true
    ) {
        self.acceptsKey = acceptsKey
        self.lockedFrame = contentRect
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        lockDelegate.owner = self
        delegate = lockDelegate
        guard locksGeometry else {
            // The windowed stage's own window: the person moves and resizes it like any window.
            isMovable = true
            collectionBehavior = [.fullScreenNone]
            return
        }
        isMovable = false
        isMovableByWindowBackground = false
        collectionBehavior = OnboardingWindowLock.collectionBehavior
        isLockArmed = true
        if OnboardingWindowLock.frameDiffers(frame, contentRect) {
            setLockedFrame(contentRect, display: false)
        }
    }

    /// False for the windowed stage's own window, which the person moves and resizes.
    var locksGeometry: Bool { isLockArmed }

    fileprivate func handleDelegateGeometryEvent() {
        guard programmaticFrameDepth == 0 else { return }
        guard isLockArmed else {
            onStageGeometryChange?()
            return
        }
        if let onGeometryViolation {
            onGeometryViolation()
        } else {
            enforceLock()
        }
    }

    /// Programmatic stage geometry update owned solely by onboarding layout logic.
    func setLockedFrame(_ frame: NSRect, display flag: Bool) {
        lockedFrame = frame
        guard OnboardingWindowLock.frameDiffers(self.frame, frame) else { return }
        programmaticFrameDepth += 1
        defer { programmaticFrameDepth -= 1 }
        super.setFrame(frame, display: flag)
    }

    /// Re-applies immovability, Mission Control collection behavior, and `lockedFrame` after any
    /// external WindowServer, Mission Control, Space, or Accessibility displacement.
    /// Returns `true` when the window had drifted and required correction.
    @discardableResult
    func enforceLock() -> Bool {
        guard isLockArmed else { return false }
        var corrected = false
        if isMiniaturized {
            deminiaturize(nil)
            corrected = true
        }
        if styleMask.contains(.fullScreen) {
            super.toggleFullScreen(nil)
            corrected = true
        }
        OnboardingWindowLock.applyStaticLock(to: self)
        if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
            setLockedFrame(lockedFrame, display: false)
            corrected = true
        }
        return corrected
    }

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { false }
    override func performDrag(with event: NSEvent) { if !isLockArmed { super.performDrag(with: event) } }
    override func center() { if !isLockArmed { super.center() } }
    override func zoom(_ sender: Any?) { if !isLockArmed { super.zoom(sender) } }
    override func performZoom(_ sender: Any?) { if !isLockArmed { super.performZoom(sender) } }
    override func miniaturize(_ sender: Any?) {}
    override func performMiniaturize(_ sender: Any?) {}
    override func toggleFullScreen(_ sender: Any?) {}

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        guard !isLockArmed || programmaticFrameDepth > 0 else {
            if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
                setLockedFrame(lockedFrame, display: flag)
            }
            return
        }
        super.setFrame(frameRect, display: flag)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool, animate animateFlag: Bool) {
        guard !isLockArmed || programmaticFrameDepth > 0 else {
            if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
                setLockedFrame(lockedFrame, display: flag)
            }
            return
        }
        super.setFrame(frameRect, display: flag, animate: animateFlag)
    }

    override func setFrameOrigin(_ point: NSPoint) {
        guard !isLockArmed || programmaticFrameDepth > 0 else {
            if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
                setLockedFrame(lockedFrame, display: true)
            }
            return
        }
        super.setFrameOrigin(point)
    }

    override func setFrameTopLeftPoint(_ point: NSPoint) {
        guard !isLockArmed || programmaticFrameDepth > 0 else {
            if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
                setLockedFrame(lockedFrame, display: true)
            }
            return
        }
        super.setFrameTopLeftPoint(point)
    }

    override func setContentSize(_ size: NSSize) {
        guard !isLockArmed || programmaticFrameDepth > 0 else {
            if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
                setLockedFrame(lockedFrame, display: true)
            }
            return
        }
        super.setContentSize(size)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        (!isLockArmed || programmaticFrameDepth > 0) ? frameRect : lockedFrame
    }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }
}
