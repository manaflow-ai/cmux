public import AppKit
public import CmuxNextDesign
package import CmuxNextScreenshots
import CmuxTheme
import CmuxNextRemoteLayer
import CmuxNextWakeups
import CmuxRemoteLayerWire
import QuartzCore

/// An any-content pane: the helper's Core Animation context shown through a `CALayerHost` in cmux's own layer tree (it
/// clips, moves and resizes in the pane's transaction), and the pane's input target. Every event the pane gets goes
/// to the helper (``RemoteLayerPaneView+Input``); cmux's shortcuts never reach it, since the key router takes them
/// first. Over the picture, ``RemoteLayerStatusView`` shows the pane's states (empty, starting, not responding,
/// ended or crashed).
public final class RemoteLayerPaneView: NSView {
    weak var session: RemoteLayerPaneSession?
    /// The shown context, 0 while none.
    public private(set) var contextID: UInt32 = 0
    /// What the helper's first responder is (does it take text, where is its caret).
    var textState = RemoteLayerMessage.TextState(accepts: false)
    let accessibility = RemoteLayerAccessibilityMirror()
    /// The helper's cursor over the pane.
    var cursor: NSCursor = .arrow
    var cursorName = RemoteLayerCursorName.arrow.rawValue
    /// The input method's composition, mirrored here (``NSTextInputClient``).
    var markedText = NSAttributedString()
    var markedSelection = NSRange(location: 0, length: 0)
    /// The operation the helper took for the current drag (its last reply).
    var dragOperation: NSDragOperation = []
    var pointerInside = false

    private let root = CALayer()
    private var remote: CALayer?
    /// Commits cmux's window after each of the helper's commits, so the window server shows the helper's new picture.
    private(set) lazy var frameNudge = RemoteLayerFrameNudge(view: self)
    /// Sends the pane's new sizes to the helper: at once, or with pacing on (`debug.remote_layer`), at most once a
    /// refresh in a live resize of the window.
    private(set) lazy var sizePacer = RemoteLayerLiveSizePacer(view: self) { [weak self] geometry in self?.sendGeometry(geometry) }
    /// With prediction on (`debug.remote_layer`), in a live resize the helper gets the size the pane will have at the
    /// vsync, a step early.
    let sizePredictor = RemoteLayerLiveSizePredictor()
    /// Each resize step and picture, when on (`debug.remote_layer {op: "resize_log"}`).
    let resizeLog = RemoteLayerResizeLog()
    /// With commit sends on (`debug.remote_layer`), in a live resize a size goes when cmux's window commits it.
    private(set) lazy var commitSend = RemoteLayerCommitSend { [weak self] geometry in self?.sendGeometry(geometry, fromCommit: true) }
    /// The size of the picture the helper last drew (``RemoteLayerMessage/Resized``), or of the one it is about to draw
    /// in step with a fenced resize. Its top-left corner sits at the pane's top left whatever its size, so a picture of
    /// the old size, while the helper catches up, keeps the view's content where it was instead of moving it.
    private var pictureSize: CGSize?
    /// The fenced resize whose picture ``pictureSize`` already expects: older pictures the helper reports are not placed.
    private var awaitedFence: UInt64?
    /// The height of the helper's canvas (its window, the root layer shown), which keeps its size while the pane
    /// resizes, with the view's top left at its top left (``RemoteLayerMessage/Resized``): placed by it, the picture's
    /// top left is the pane's in every frame, whatever size the helper last drew. Nil: a helper without one.
    private var canvasHeight: Double?
    /// Off only for a comparison (`debug.remote_layer {op: "resize"}` in DEV builds): the picture's bottom at the pane's
    /// bottom, as before, so a picture of the old size moves the view's content up or down while the helper catches up.
    var pinsPictureTop = true {
        didSet { placePicture() }
    }
    private let status = RemoteLayerStatusView()
    /// The geometry the helper was last sent, and the newest one the view had (newer while the pacer holds one).
    private var lastGeometry: RemoteLayerMessage.Geometry?
    private var seenGeometry: RemoteLayerMessage.Geometry?
    private var lastAppearance: RemoteLayerMessage.Appearance?
    private var lastActive: Bool?
    /// The window whose key look the pane follows (``KeyFamilyFollowing``).
    private weak var followedWindow: NSWindow?
    private var tracking: NSTrackingArea?

    public override init(frame: NSRect) {
        super.init(frame: frame)
        root.masksToBounds = true
        root.actions = Self.noActions
        layer = root
        wantsLayer = true
        status.frame = bounds
        status.autoresizingMask = [.width, .height]
        status.onStart = { [weak self] in self?.session?.start() }
        status.onForceQuit = { [weak self] in self?.session?.forceQuit() }
        status.onAdd = { [weak self] in self?.session?.askAboutBlockedHelper() }
        status.onUseBuild = { [weak self] event in self?.session?.useBuildPressed(event) }
        status.onChoose = { [weak self] url in self?.session?.start(.launch(path: url.path, arguments: [])) }
        addSubview(status)
        registerForDraggedTypes([.string, .fileURL, .URL, .png, .tiff, .pdf, .rtf, .html])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("cmux.remote-layer.pane")
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Unflipped: the helper window's root layer has its origin at the bottom left.
    public override var isFlipped: Bool { false }
    public override var acceptsFirstResponder: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Shows context `id` (0 shows nothing: the helper ended or has not drawn yet).
    func show(contextID id: UInt32) {
        guard id != contextID else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        remote?.removeFromSuperlayer()
        remote = nil
        contextID = 0
        if id != 0 {
            let host = CALayerHost()
            host.contextId = id
            host.anchorPoint = .zero
            host.actions = Self.noActions
            // The frame nudge steps its opacity just under 1: blended layer by layer, never drawn offscreen first.
            host.allowsGroupOpacity = false
            root.insertSublayer(host, at: 0)
            remote = host
            contextID = id
            placePicture()
        }
        frameNudge.host(remote)
        CATransaction.commit()
        // A gone helper's elements go with its picture; a new context keeps them until the helper sends its tree.
        if id == 0 {
            accessibility.update([], in: self)
            pictureSize = nil
            awaitedFence = nil
            canvasHeight = nil
        }
    }

    /// The helper committed a frame (``RemoteLayerMessage/frame``): cmux's window commits too, or the window server
    /// would not show it.
    func helperCommitted() {
        frameNudge.helperCommitted()
    }

    /// The hosted picture's origin (the layer's bottom left, in this unflipped view): its top at the pane's top.
    private func placePicture() {
        guard let remote else { return }
        let height = pictureSize?.height ?? bounds.height
        guard let canvasHeight else {
            remote.position = CGPoint(x: 0, y: pinsPictureTop ? bounds.height - height : 0)
            return
        }
        // Unpinned (a comparison): the drawn view's bottom at the pane's bottom, as without a canvas.
        remote.position = CGPoint(x: 0, y: pinsPictureTop ? bounds.height - canvasHeight : height - canvasHeight)
    }

    /// Where the hosted picture's bottom-left corner sits in the pane (nil: no picture).
    var picturePosition: CGPoint? { remote?.position }
    /// The hosted picture's opacity (nil: no picture): the frame nudge steps it.
    var pictureOpacity: Float? { remote?.opacity }

    /// The helper drew a picture of this size (for fenced resize `fence`, if any), on a canvas of this height, if any.
    func pictureResized(width: Double, height: Double, fence: UInt64?, canvasHeight: Double?, committed: UInt64? = nil) {
        resizeLog.add(["k": "resized", "t": DispatchTime.now().uptimeNanoseconds, "committed": committed ?? 0, "w": width, "h": height,
                       "fence": fence ?? 0])
        if canvasHeight != self.canvasHeight {
            self.canvasHeight = canvasHeight
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            placePicture()
            CATransaction.commit()
        }
        if let awaitedFence {
            // A picture from before the fenced resize this pane already placed for: it is not the one on screen next.
            guard let fence, fence >= awaitedFence else { return }
            self.awaitedFence = nil
        }
        pictureSize = CGSize(width: width, height: height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        placePicture()
        CATransaction.commit()
    }

    /// The helper let fence `fence` go (it could not draw it in time), or a new size went without a fence (nil): the
    /// pictures it draws come without one, and are placed as they come.
    func fenceReleased(_ fence: UInt64?) {
        if let awaitedFence, awaitedFence <= fence ?? .max { self.awaitedFence = nil }
    }

    /// Fenced resize `fence`: the helper's picture of this size shows in the same frame as the pane's, so it is placed
    /// for it now.
    func expectPicture(width: Double, height: Double, fence: UInt64) {
        pictureSize = CGSize(width: width, height: height)
        awaitedFence = fence
        placePicture()
    }

    func showPhase(_ phase: RemoteLayerPaneSession.Phase, name: String) {
        status.show(phase, name: name)
        // A picture that is still there (a hang) stays under the dimmed status; a gone helper's goes.
        if case .ended = phase { show(contextID: 0) }
    }

    /// The status card's state (`remoteLayer.state`).
    public var statusState: String { status.shownState }

    func showError(_ message: String) {
        status.showError(message)
    }

    /// The Preview strip over a build the person has not chosen to use, or none.
    func showPreview(_ shown: Bool) {
        status.showPreview(shown)
    }

    // MARK: Geometry, look and window state

    /// The first message's fields, once the view is in a window with a size.
    func hello() -> RemoteLayerMessage.Hello? {
        guard let geometry = currentGeometry() else { return nil }
        lastGeometry = geometry
        seenGeometry = geometry
        sizePacer.discard()
        let appearance = currentAppearance()
        lastAppearance = appearance
        let active = isActive
        lastActive = active
        // `canvas`: the picture is placed by `resized.canvasHeight` (``placePicture()``).
        return .init(geometry: geometry, appearance: appearance, focused: window?.firstResponder === self, active: active, canvas: true)
    }

    private func currentGeometry() -> RemoteLayerMessage.Geometry? {
        guard let window, bounds.width >= 1, bounds.height >= 1 else { return nil }
        let screen = window.convertToScreen(convert(bounds, to: nil))
        return .init(width: bounds.width, height: bounds.height, screenX: screen.minX, screenY: screen.minY, scale: window.backingScaleFactor)
    }

    private func currentAppearance() -> RemoteLayerMessage.Appearance {
        let tokens = themeScope.tokens
        return .init(dark: effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                     background: Self.hex(tokens.contentBackground), foreground: Self.hex(tokens.textPrimary),
                     accent: Self.hex(tokens.accent))
    }

    /// `#rrggbb` (a theme color's description, without its alpha suffix).
    static func hex(_ color: ThemeRGB) -> String { String(color.description.prefix(7)) }

    private var isActive: Bool {
        guard let window, NSApp.isActive else { return false }
        return window.isKeyWindow || (window.isMainWindow && !window.keyFamilyLooksInactive)
    }

    /// Where the pane is on screen can change with no view callback (the window moved): it is read again before each
    /// input event, since what the helper shows outside its pane (a menu, the input method's candidates) opens on input.
    func reportGeometry() {
        guard let geometry = currentGeometry(), geometry != seenGeometry else { return }
        seenGeometry = geometry
        // The pane moved or resized: cmux's window commits this turn, over the helper's pictures so far.
        frameNudge.windowCommits()
        sizePacer.offer(geometry)
    }

    /// Sends `geometry` to the helper (now, or at a refresh of a live resize: ``RemoteLayerLiveSizePacer``). In a live
    /// resize with prediction on, the size the pane will have at the vsync instead (``RemoteLayerLiveSizePredictor``).
    private func sendGeometry(_ actual: RemoteLayerMessage.Geometry, predicting: Bool = true, fromCommit: Bool = false) {
        let screen = window?.screen
        let now = DispatchTime.now().uptimeNanoseconds
        let period = screen?.displayUpdateGranularity ?? 0
        // The helper draws a new size in step by the vsync this frame of cmux's makes.
        let deadline = RemoteLayerPaneFences.vsyncDeadline(now: now, last: screen?.lastDisplayUpdateTimestamp ?? 0, period: period)
        let live = inLiveResize
        // Commit sends: the size waits for the window's commit of this step (RemoteLayerCommitSend).
        if live, !fromCommit, commitSend.sends, commitSend.hold(actual) {
            return logStep(actual, sent: nil, now: now, deadline: deadline, live: live, ahead: -1)
        }
        var geometry = actual
        var fenced = !live
        var ahead = 0
        var again = false
        if predicting, live, sizePredictor.predicts {
            let nanos = UInt64((period > 0.002 ? period : 1.0 / 60) * 1e9)
            let plan = sizePredictor.plan(actual, sent: lastGeometry, now: now, deadline: deadline, period: nanos)
            schedulePauseCheck()
            guard let plan else { return logStep(actual, sent: nil, now: now, deadline: deadline, live: live, ahead: 0) }
            geometry = plan.geometry
            ahead = plan.ahead
            if plan.correction, sizePredictor.fencesCorrections { fenced = true }
            // A hit sent again: only to carry a fence for this commit, which the helper answers once its picture of this
            // size (drawn since the step before) is committed.
            if plan.hit, sizePredictor.fencesHits { fenced = true; again = true }
        }
        guard again || geometry != lastGeometry else {
            return logStep(actual, sent: nil, now: now, deadline: deadline, live: live, ahead: 0)
        }
        logStep(actual, sent: geometry, now: now, deadline: deadline, live: live, ahead: ahead)
        let sizeChanged = again || geometry.width != lastGeometry?.width || geometry.height != lastGeometry?.height
        lastGeometry = geometry
        let root = root
        session?.sendGeometry(geometry, sizeChanged: sizeChanged, deadline: deadline, liveResize: !fenced,
                              fenceSource: RemoteLayerCoreAnimationContext(layer: root))
    }

    private var pauseGeneration = 0
    private let pauseTimer = DemandTimer(owner: "remote-layer.predict-pause")

    /// The drag stopped between steps with a predicted size at the helper: the pane's own goes.
    private func schedulePauseCheck() {
        guard let at = sizePredictor.pauseCheck else { return }
        pauseGeneration += 1
        let generation = pauseGeneration
        let now = DispatchTime.now().uptimeNanoseconds
        pauseTimer.schedule(after: .nanoseconds(Int64(at > now ? at - now : 0))) { @MainActor [weak self] in
            guard let self, self.pauseGeneration == generation,
                  let geometry = self.sizePredictor.pausedGeometry(now: DispatchTime.now().uptimeNanoseconds) else { return }
            self.resizeLog.add(["k": "pause", "t": DispatchTime.now().uptimeNanoseconds])
            self.sendGeometry(geometry, predicting: false)
        }
    }

    private func logStep(_ actual: RemoteLayerMessage.Geometry, sent: RemoteLayerMessage.Geometry?, now: UInt64, deadline: UInt64, live: Bool,
                         ahead: Int) {
        resizeLog.add(["k": "step", "t": now, "deadline": deadline, "live": live, "w": actual.width, "h": actual.height,
                       "x": actual.screenX, "top": actual.screenY + actual.height, "win_w": window?.frame.width ?? 0,
                       "win_h": window?.frame.height ?? 0, "sent_w": sent?.width ?? 0, "sent_h": sent?.height ?? 0, "ahead": ahead,
                       "vsync_last": window?.screen?.lastDisplayUpdateTimestamp ?? 0])
    }

    func reportActivation() {
        let active = isActive
        guard active != lastActive else { return }
        lastActive = active
        session?.sendState(.activation(.init(active: active)))
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportGeometry()
        placePicture()
    }

    public override func layout() {
        super.layout()
        reportGeometry()
        placePicture()
    }

    /// The person let go of the window's edge: the drag's last size goes now if the pacer still holds it.
    public override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        sizePacer.flush()
        commitSend.flush()
        // A predicted size the drag never reached: the pane's own goes now.
        sizePredictor.ended()
        resizeLog.add(["k": "end", "t": DispatchTime.now().uptimeNanoseconds])
        if let seenGeometry, seenGeometry != lastGeometry, sizePacer.held == nil { sendGeometry(seenGeometry, predicting: false) }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if followedWindow !== window {
            followedWindow?.unfollowKeyFamily(self)
            window?.followKeyFamily(self)
            followedWindow = window
        }
        guard window != nil else { return }
        reportGeometry()
        reportActivation()
        session?.sendHelloIfReady()
    }

    /// The window moved to a screen of another scale.
    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        reportGeometry()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let appearance = currentAppearance()
        guard appearance != lastAppearance else { return }
        lastAppearance = appearance
        session?.sendState(.appearance(appearance))
        status.needsDisplay = true
    }

    // MARK: Focus

    public override func becomeFirstResponder() -> Bool {
        session?.sendState(.focus(.init(focused: true)))
        return true
    }

    public override func resignFirstResponder() -> Bool {
        if hasMarkedText() {
            unmarkText()
            inputContext?.discardMarkedText()
        }
        session?.sendState(.focus(.init(focused: false)))
        return true
    }

    // MARK: Cursor

    func applyCursor(_ message: RemoteLayerMessage.Cursor) {
        cursorName = message.name
        cursor = Self.cursor(for: message)
        if pointerInside { cursor.set() }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
        guard !isServedByPanePointerArea else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    public override func cursorUpdate(with event: NSEvent) {
        cursor.set()
    }

    /// The pane's size in pixels on its window's screen: the most a snapshot picture of the helper's view can be.
    var pixelSize: (width: Int, height: Int) {
        let scale = max(window?.backingScaleFactor ?? 1, 1)
        return (Int((bounds.width * scale).rounded(.up)), Int((bounds.height * scale).rounded(.up)))
    }

    // MARK: Accessibility

    public override func accessibilityChildren() -> [Any]? {
        accessibility.children(of: self)
    }

    public override func accessibilityLabel() -> String? {
        session?.tabTitle
    }

    static let noActions: [String: any CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "sublayers": NSNull(), "contents": NSNull(), "hidden": NSNull(),
        "opacity": NSNull(),
    ]
}

extension RemoteLayerPaneView: KeyFamilyFollowing {
    /// The window gained or lost the keyboard (another window, another app): the helper draws active or inactive.
    public func keyFamilyChanged(inactive: Bool) { reportActivation() }
}

extension RemoteLayerPaneView: PanePointerFollowing {
    public func panePointerCursor(at point: NSPoint) -> NSCursor? { contextID == 0 ? nil : cursor }
    public func panePointerEntered(with event: NSEvent) { pointerEntered(event) }
    public func panePointerMoved(with event: NSEvent) { mouseMoved(with: event) }
    public func panePointerExited(with event: NSEvent) { mouseExited(with: event) }
}
