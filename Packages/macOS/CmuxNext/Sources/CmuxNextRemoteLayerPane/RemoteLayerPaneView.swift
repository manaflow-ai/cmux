public import AppKit
public import CmuxNextDesign
package import CmuxNextScreenshots
import CmuxTheme
import CmuxNextRemoteLayer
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
    /// The size of the picture the helper last drew (``RemoteLayerMessage/Resized``), or of the one it is about to draw
    /// in step with a fenced resize. Its top-left corner sits at the pane's top left whatever its size, so a picture of
    /// the old size, while the helper catches up, keeps the view's content where it was instead of moving it.
    private var pictureSize: CGSize?
    /// The fenced resize whose picture ``pictureSize`` already expects: older pictures the helper reports are not placed.
    private var awaitedFence: UInt64?
    /// Off only for a comparison (`debug.remote_layer {op: "resize"}` in DEV builds): the picture's bottom at the pane's
    /// bottom, as before, so a picture of the old size moves the view's content up or down while the helper catches up.
    var pinsPictureTop = true {
        didSet { placePicture() }
    }
    private let status = RemoteLayerStatusView()
    private var lastGeometry: RemoteLayerMessage.Geometry?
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
            root.insertSublayer(host, at: 0)
            remote = host
            contextID = id
            placePicture()
        }
        CATransaction.commit()
        // A gone helper's elements go with its picture; a new context keeps them until the helper sends its tree.
        if id == 0 {
            accessibility.update([], in: self)
            pictureSize = nil
            awaitedFence = nil
        }
    }

    /// The hosted picture's origin (the layer's bottom left, in this unflipped view): its top at the pane's top.
    private func placePicture() {
        guard let remote else { return }
        let height = pictureSize?.height ?? bounds.height
        remote.position = CGPoint(x: 0, y: pinsPictureTop ? bounds.height - height : 0)
    }

    /// Where the hosted picture's bottom-left corner sits in the pane (nil: no picture).
    var picturePosition: CGPoint? { remote?.position }

    /// The helper drew a picture of this size (for fenced resize `fence`, if any).
    func pictureResized(width: Double, height: Double, fence: UInt64?) {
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

    // MARK: Geometry, look and window state

    /// The first message's fields, once the view is in a window with a size.
    func hello() -> RemoteLayerMessage.Hello? {
        guard let geometry = currentGeometry() else { return nil }
        lastGeometry = geometry
        let appearance = currentAppearance()
        lastAppearance = appearance
        let active = isActive
        lastActive = active
        return .init(geometry: geometry, appearance: appearance, focused: window?.firstResponder === self, active: active)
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
        guard let geometry = currentGeometry(), geometry != lastGeometry else { return }
        let sizeChanged = geometry.width != lastGeometry?.width || geometry.height != lastGeometry?.height
        lastGeometry = geometry
        let root = root
        session?.sendGeometry(geometry, sizeChanged: sizeChanged, fenceSource: RemoteLayerCoreAnimationContext(layer: root))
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

    static func cursor(for message: RemoteLayerMessage.Cursor) -> NSCursor {
        switch RemoteLayerCursorName(rawValue: message.name) ?? .arrow {
        case .arrow: return .arrow
        case .iBeam: return .iBeam
        case .pointingHand: return .pointingHand
        case .openHand: return .openHand
        case .closedHand: return .closedHand
        case .crosshair: return .crosshair
        case .resizeLeftRight: return .resizeLeftRight
        case .resizeUpDown: return .resizeUpDown
        case .operationNotAllowed: return .operationNotAllowed
        case .dragCopy: return .dragCopy
        case .dragLink: return .dragLink
        case .contextualMenu: return .contextualMenu
        case .iBeamVertical: return .iBeamCursorForVerticalLayout
        case .disappearingItem: return .disappearingItem
        case .custom:
            // A custom cursor: at most 256 x 256 points, else the arrow.
            guard let png = message.png, let data = Data(base64Encoded: png), let image = NSImage(data: data),
                  image.size.width <= 256, image.size.height <= 256 else { return .arrow }
            return NSCursor(image: image, hotSpot: NSPoint(x: message.hotX, y: message.hotY))
        }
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

extension RemoteLayerPaneView {
    /// The any-content panes shown in `window` as layers of a screenshot of the window: the window server's image of
    /// the window leaves hosted contexts out, so each running helper's own picture is painted over its pane, under the
    /// window's in-window overlays (a dialog's card) and inside the part of the pane that shows. A helper that gives no
    /// picture, or does not respond, gets the not-captured stripes. Panes without a helper are the window's own drawing.
    /// - Returns: The layers, how many panes they stand for, and how many gave no picture.
    package static func pictureLayers(in window: NSWindow) async -> (layers: [WindowImageLayer], pages: Int, failed: Int) {
        var panes: [RemoteLayerPaneView] = []
        func collect(_ view: NSView) {
            if let pane = view as? RemoteLayerPaneView {
                let phase = pane.session?.phase
                if !pane.isHiddenOrHasHiddenAncestor, phase == .running || phase == .notResponding { panes.append(pane) }
                return
            }
            view.subviews.forEach(collect)
        }
        if let content = window.contentView { collect(content) }
        let shown = panes.map { (rect: $0.convert($0.bounds, to: nil), shown: $0.convert($0.visibleRect, to: nil)) }
        // Every pane at once, so helpers that do not answer cost one timeout, not one each. A hung helper cannot draw a
        // picture; the screen shows its last frame, dimmed.
        let sessions = panes.map { $0.session?.phase == .running ? $0.session : nil }
        let asks = sessions.enumerated().map { index, session in
            // task-owner: awaited just below, in pane order; inherits this main-actor method's isolation
            Task { shown[index].shown.isEmpty ? nil : await session?.picture() }
        }
        var images: [CGImage?] = []
        for ask in asks { images.append(await ask.value) }
        let holes = WindowOverlayHost.inWindowOverlayRects(of: window)
        var result: (layers: [WindowImageLayer], pages: Int, failed: Int) = ([], 0, 0)
        for (index, frame) in shown.enumerated() where !frame.shown.isEmpty {
            result.pages += 1
            guard let image = images[index] else {
                result.failed += 1
                result.layers += Self.rects(frame.shown, minus: holes).map { .notCaptured($0) }  // a dialog's card stays
                continue
            }
            result.layers.append(.page(image, frame.rect, holes: holes, clip: WindowImageClip(CGPath(rect: frame.shown, transform: nil))))
        }
        return result
    }
    /// `rect` without `holes`, as rects that do not overlap.
    static func rects(_ rect: NSRect, minus holes: [NSRect]) -> [NSRect] {
        holes.reduce([rect]) { pieces, hole in
            pieces.flatMap { piece -> [NSRect] in
                let cut = piece.intersection(hole)
                guard !cut.isEmpty else { return [piece] }
                return [
                    NSRect(x: piece.minX, y: piece.minY, width: piece.width, height: cut.minY - piece.minY),
                    NSRect(x: piece.minX, y: cut.maxY, width: piece.width, height: piece.maxY - cut.maxY),
                    NSRect(x: piece.minX, y: cut.minY, width: cut.minX - piece.minX, height: cut.height),
                    NSRect(x: cut.maxX, y: cut.minY, width: piece.maxX - cut.maxX, height: cut.height),
                ].filter { $0.width > 0 && $0.height > 0 }
            }
        }
    }
}
