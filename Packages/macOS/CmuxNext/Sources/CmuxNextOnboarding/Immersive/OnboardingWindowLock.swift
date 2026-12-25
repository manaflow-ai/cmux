public import AppKit
import CmuxNextDesign

/// Shared window-lock policy for onboarding's Theater Window and its attached child surfaces.
///
/// The parent Theater Window participates normally in macOS Spaces, Mission Control, and dragging,
/// while child stage surfaces and the embedded showcase window stay locked in frame and relative
/// offset so nothing can be resized, tiled, or torn out of the Theater Window.
@MainActor
enum OnboardingWindowLock {
    /// Collection behavior for the parent Theater Window (`backdropWindow` and launch curtain):
    /// participates natively in macOS Spaces, Mission Control, and window switching while blocking
    /// Split View tiling so the studio layout keeps its exact proportions.
    static let theaterCollectionBehavior: NSWindow.CollectionBehavior = [
        .managed,
        .fullScreenDisallowsTiling,
    ]

    /// Collection behavior for child surfaces attached to the Theater Window (`overlayWindow`,
    /// Tour HUDs, spotlight/blockers, coachmark, calculator demo, and the embedded `featuredAppWindow`):
    /// skipped by Cmd+` cycling (so only the single Theater Window appears) and disallows tiling,
    /// while traveling cleanly with the parent Theater Window across Mission Control and Spaces.
    static let collectionBehavior: NSWindow.CollectionBehavior = [
        .ignoresCycle,
        .fullScreenDisallowsTiling,
    ]

    static func frameDiffers(_ lhs: NSRect, _ rhs: NSRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(lhs.minX - rhs.minX) > tolerance
            || abs(lhs.minY - rhs.minY) > tolerance
            || abs(lhs.width - rhs.width) > tolerance
            || abs(lhs.height - rhs.height) > tolerance
    }

    static func applyStaticLock(to window: NSWindow, isTheaterWindow: Bool = false) {
        let targetMovable = isTheaterWindow
        if window.isMovable != targetMovable { window.isMovable = targetMovable }
        if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
        let targetBehavior = isTheaterWindow ? theaterCollectionBehavior : collectionBehavior
        if window.collectionBehavior != targetBehavior {
            window.collectionBehavior = targetBehavior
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

/// Borderless window used for onboarding stage surfaces:
/// - When `isTheaterWindow == true` (`backdropWindow`), acts as the single draggable, minimizable,
///   fixed-size parent Theater Window in macOS Spaces and Mission Control.
/// - When `isTheaterWindow == false` (overlay, Tour HUDs, spotlight, blockers, coachmark, calculator),
///   stays locked relative to the Theater Window and rejects external moves/resizes/minimizes.
final class ImmersiveStageWindow: NSWindow {
    @MainActor
    private final class LockDelegate: NSObject, NSWindowDelegate {
        weak var owner: ImmersiveStageWindow?
        func windowDidMove(_ notification: Notification) { owner?.handleDelegateMoveEvent() }
        func windowDidResize(_ notification: Notification) { owner?.handleDelegateGeometryEvent() }
        func windowDidChangeScreen(_ notification: Notification) { owner?.handleDelegateGeometryEvent() }
        func windowDidMiniaturize(_ notification: Notification) { owner?.handleDelegateMiniaturizeEvent() }
        func windowDidDeminiaturize(_ notification: Notification) { owner?.handleDelegateDeminiaturizeEvent() }
    }

    var acceptsKey: Bool
    let isTheaterWindow: Bool
    var onResignKey: (@MainActor () -> Void)?
    /// Set by the hand-off while it runs: a stage window taking key is the person back on onboarding.
    var onBecomeKey: (@MainActor () -> Void)?
    /// Invoked when AppKit reports an external move, resize, screen change, or miniaturize on a locked child window.
    var onGeometryViolation: (@MainActor () -> Void)?
    /// Invoked when the parent Theater Window moves externally (e.g., Space/display relocation).
    var onTheaterDidMove: (@MainActor () -> Void)?
    /// Invoked when the parent Theater Window restores from the macOS Dock.
    var onTheaterDidDeminiaturize: (@MainActor () -> Void)?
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
        isTheaterWindow: Bool = false
    ) {
        self.acceptsKey = acceptsKey
        self.isTheaterWindow = isTheaterWindow
        self.lockedFrame = contentRect
        super.init(contentRect: contentRect, styleMask: styleMask, backing: backing, defer: flag)
        lockDelegate.owner = self
        delegate = lockDelegate
        OnboardingWindowLock.applyStaticLock(to: self, isTheaterWindow: isTheaterWindow)
        isLockArmed = true
        if OnboardingWindowLock.frameDiffers(frame, contentRect) {
            setLockedFrame(contentRect, display: false)
        }
    }

    fileprivate func handleDelegateMoveEvent() {
        guard isLockArmed, programmaticFrameDepth == 0 else { return }
        if isTheaterWindow {
            // The coordinator needs the previous origin to translate every child lock.
            guard frame.origin != lockedFrame.origin else { return }
            onTheaterDidMove?()
            lockedFrame.origin = frame.origin
            return
        }
        handleDelegateGeometryEvent()
    }

    fileprivate func handleDelegateMiniaturizeEvent() {
        guard isLockArmed, programmaticFrameDepth == 0 else { return }
        if isTheaterWindow { return }
        handleDelegateGeometryEvent()
    }

    fileprivate func handleDelegateDeminiaturizeEvent() {
        guard isLockArmed else { return }
        if isTheaterWindow {
            onTheaterDidDeminiaturize?()
        }
    }

    fileprivate func handleDelegateGeometryEvent() {
        guard isLockArmed, programmaticFrameDepth == 0 else { return }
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

    /// Updates `lockedFrame.origin` after the parent Theater Window moved in lockstep with AppKit.
    func syncLockedOriginWithoutMove(_ origin: NSPoint) {
        lockedFrame.origin = origin
    }

    /// Shifts `lockedFrame` by `(dx, dy)` when the parent Theater Window translates.
    func shiftLockedFrame(dx: CGFloat, dy: CGFloat, moveWindowIfDetached: Bool) {
        let shifted = NSRect(x: lockedFrame.minX + dx, y: lockedFrame.minY + dy, width: lockedFrame.width, height: lockedFrame.height)
        lockedFrame = shifted
        if moveWindowIfDetached, OnboardingWindowLock.frameDiffers(frame, shifted) {
            programmaticFrameDepth += 1
            defer { programmaticFrameDepth -= 1 }
            super.setFrame(shifted, display: false)
        }
    }

    /// Minimizes the parent Theater Window to the macOS Dock when the user clicks its yellow traffic light.
    func performTheaterMiniaturize() {
        guard isTheaterWindow else { return }
        if !styleMask.contains(.miniaturizable) {
            styleMask.insert(.miniaturizable)
        }
        super.miniaturize(nil)
    }

    /// Re-applies collection behavior, immovability (for child surfaces), and `lockedFrame`.
    /// Returns `true` when the window had drifted and required correction.
    @discardableResult
    func enforceLock() -> Bool {
        if isTheaterWindow && isMiniaturized {
            return false
        }
        var corrected = false
        if !isTheaterWindow && isMiniaturized {
            deminiaturize(nil)
            corrected = true
        }
        if styleMask.contains(.fullScreen) {
            super.toggleFullScreen(nil)
            corrected = true
        }
        OnboardingWindowLock.applyStaticLock(to: self, isTheaterWindow: isTheaterWindow)
        if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
            setLockedFrame(lockedFrame, display: false)
            corrected = true
        }
        return corrected
    }

    override var canBecomeKey: Bool { acceptsKey }
    override var canBecomeMain: Bool { isTheaterWindow }
    override func performDrag(with event: NSEvent) {
        if isTheaterWindow { super.performDrag(with: event) }
    }
    override func center() {}
    override func zoom(_ sender: Any?) {}
    override func performZoom(_ sender: Any?) {}
    override func miniaturize(_ sender: Any?) {
        if isTheaterWindow { super.miniaturize(sender) }
    }
    override func performMiniaturize(_ sender: Any?) {
        if isTheaterWindow { super.performMiniaturize(sender) }
    }
    override func toggleFullScreen(_ sender: Any?) {}

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        if isTheaterWindow, isLockArmed, programmaticFrameDepth == 0 {
            let fixedSize = NSRect(origin: frameRect.origin, size: lockedFrame.size)
            super.setFrame(fixedSize, display: flag)
            handleDelegateMoveEvent()
            return
        }
        guard !isLockArmed || programmaticFrameDepth > 0 else {
            if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
                setLockedFrame(lockedFrame, display: flag)
            }
            return
        }
        super.setFrame(frameRect, display: flag)
    }

    override func setFrame(_ frameRect: NSRect, display flag: Bool, animate animateFlag: Bool) {
        if isTheaterWindow, isLockArmed, programmaticFrameDepth == 0 {
            let fixedSize = NSRect(origin: frameRect.origin, size: lockedFrame.size)
            super.setFrame(fixedSize, display: flag, animate: animateFlag)
            handleDelegateMoveEvent()
            return
        }
        guard !isLockArmed || programmaticFrameDepth > 0 else {
            if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
                setLockedFrame(lockedFrame, display: flag)
            }
            return
        }
        super.setFrame(frameRect, display: flag, animate: animateFlag)
    }

    override func setFrameOrigin(_ point: NSPoint) {
        if isTheaterWindow, isLockArmed, programmaticFrameDepth == 0 {
            super.setFrameOrigin(point)
            handleDelegateMoveEvent()
            return
        }
        guard !isLockArmed || programmaticFrameDepth > 0 else {
            if OnboardingWindowLock.frameDiffers(frame, lockedFrame) {
                setLockedFrame(lockedFrame, display: true)
            }
            return
        }
        super.setFrameOrigin(point)
    }

    override func setFrameTopLeftPoint(_ point: NSPoint) {
        if isTheaterWindow, isLockArmed, programmaticFrameDepth == 0 {
            let origin = NSPoint(x: point.x, y: point.y - lockedFrame.height)
            super.setFrameOrigin(origin)
            handleDelegateMoveEvent()
            return
        }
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
        if isTheaterWindow, isLockArmed, programmaticFrameDepth == 0 {
            return NSRect(origin: frameRect.origin, size: lockedFrame.size)
        }
        return (!isLockArmed || programmaticFrameDepth > 0) ? frameRect : lockedFrame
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
