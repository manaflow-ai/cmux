public import AppKit
import CmuxNextDesign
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
    private let status = RemoteLayerStatusView()
    private var lastGeometry: RemoteLayerMessage.Geometry?
    private var lastAppearance: RemoteLayerMessage.Appearance?
    private var lastActive: Bool?
    private var windowObservers: [NSObjectProtocol] = []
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
            host.position = .zero
            host.actions = Self.noActions
            root.insertSublayer(host, at: 0)
            remote = host
            contextID = id
        }
        CATransaction.commit()
        accessibility.update([], in: self)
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

    private var isActive: Bool { NSApp.isActive && window?.isKeyWindow == true }

    func reportGeometry() {
        guard let geometry = currentGeometry(), geometry != lastGeometry else { return }
        lastGeometry = geometry
        session?.sendState(.geometry(geometry))
    }

    private func reportActivation() {
        let active = isActive
        guard active != lastActive else { return }
        lastActive = active
        session?.sendState(.activation(.init(active: active)))
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        reportGeometry()
    }

    public override func layout() {
        super.layout()
        reportGeometry()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else { return }
        let center = NotificationCenter.default
        let geometry: (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.reportGeometry() } }
        let activation: (Notification) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.reportActivation() } }
        windowObservers = [
            center.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main, using: geometry),
            center.addObserver(forName: NSWindow.didChangeBackingPropertiesNotification, object: window, queue: .main, using: geometry),
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main, using: geometry),
            center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main, using: activation),
            center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main, using: activation),
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: activation),
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: activation),
        ]
        reportGeometry()
        reportActivation()
        session?.sendHelloIfReady()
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

extension RemoteLayerPaneView: PanePointerFollowing {
    public func panePointerCursor(at point: NSPoint) -> NSCursor? { contextID == 0 ? nil : cursor }
    public func panePointerEntered(with event: NSEvent) { pointerEntered(event) }
    public func panePointerMoved(with event: NSEvent) { mouseMoved(with: event) }
    public func panePointerExited(with event: NSEvent) { mouseExited(with: event) }
}
