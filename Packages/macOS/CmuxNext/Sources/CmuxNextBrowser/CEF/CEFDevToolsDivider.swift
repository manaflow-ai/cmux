import AppKit
import CmuxNextDesign

/// The line between a CEF page and its docked DevTools. Drag it to resize
/// (the page and DevTools windows punch a hole for its grab area, so the
/// mouse reaches it over both); its menu moves DevTools like the dock
/// side items of the DevTools menu.
final class CEFDevToolsDivider: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let separator: ColorKey
        let accent: ColorKey
        let scale: CGFloat
    }

    struct GlowKey: Equatable {
        let boundsSize: NSSize
        let isSide: Bool
    }
    weak var devTools: CEFDevToolsController?
    private(set) var dragging = false { didSet { if dragging != oldValue { updateGlow() } } }
    private var hovered = false { didSet { if hovered != oldValue { updateGlow() } } }
    private(set) var cachedGlowKey: GlowKey?
    private var dragStartLayout: CEFDevToolsLayout?
    private var dragKeyMonitor: Any?
    private var dragFocusObservers: [NSObjectProtocol] = []
    /// The accent band over the line while hovered or dragged (`DividerGlowBand`); it stays
    /// inside this view, which the page and DevTools windows leave uncovered.
    let glow = DividerGlowBand()
    private var trackingArea: NSTrackingArea?
    private var appliedThemeKey: ThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?
    var onPlaceGlow: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(glow.layer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    /// The page and DevTools are their own windows and take key when used,
    /// so the drag's first click often lands while cmux's window is not key.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let devTools, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let color = performWithTheme { Borders.color(Palette.separator).cgColor }
        ctx.setFillColor(color)
        let line = devTools.layout.dock.isSide
            ? CGRect(x: bounds.midX - CEFDevToolsLayout.lineThickness / 2, y: 0, width: CEFDevToolsLayout.lineThickness, height: bounds.height)
            : CGRect(x: 0, y: bounds.midY - CEFDevToolsLayout.lineThickness / 2, width: bounds.width, height: CEFDevToolsLayout.lineThickness)
        ctx.fill(line)
    }

    /// A new size places the glow at once (geometry only). No `layout()` override: AppKit marks a view that overrides it
    /// as needing layout on every size change, so a pane resize's motion frame would lay this view out (S5, STATUS 13849).
    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed { placeGlow() }
    }

    private func placeGlow() {
        let side = devTools?.layout.dock.isSide ?? true
        let key = GlowKey(boundsSize: bounds.size, isSide: side)
        guard cachedGlowKey != key else { return }
        cachedGlowKey = key
        let t = CEFDevToolsLayout.lineThickness
        let line = side
            ? NSRect(x: bounds.midX - t / 2, y: 0, width: t, height: bounds.height)
            : NSRect(x: 0, y: bounds.midY - t / 2, width: bounds.width, height: t)
        glow.place(along: line, vertical: side)
        onPlaceGlow?()
    }

    private func applyTheme() {
        let scale = window?.backingScaleFactor ?? 2
        var changed = false
        performWithTheme {
            let separator = Borders.color(Palette.separator)
            let accent = Palette.accent
            let key: ThemeKey?
            if let sepKey = ColorKey(separator), let accentKey = ColorKey(accent) {
                key = ThemeKey(separator: sepKey, accent: accentKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            appliedThemeKey = key
            changed = true
        }
        guard changed else { return }
        glow.applyTheme(self)
        onApplyTheme?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
        placeGlow()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyTheme()
    }

    /// Its own tracking area and cursor rect only where no layout screen serves it (``PanePointerFollowing``): in a pane
    /// the screen's one area gives its hover and resize cursor (RESIZE MAIN BUDGET).
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&trackingArea, options: [.mouseEnteredAndExited, .activeAlways], enabled: !isServedByPanePointerArea)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    /// Removed mid-hover or mid-drag: no exit or release arrives, so the band goes out with it.
    override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil {
            endDragWithoutRestoring()
            hovered = false
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            endDragWithoutRestoring()
            hovered = false
        }
    }

    private func updateGlow() {
        glow.set(dragging ? .dragging : hovered ? .hovered : .rest)
    }

    private var resizeCursor: NSCursor { devTools?.layout.dock.isSide == true ? .resizeLeftRight : .resizeUpDown }

    override func resetCursorRects() {
        if !isServedByPanePointerArea { addCursorRect(bounds, cursor: resizeCursor) }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        dragStartLayout = devTools?.layout
        dragging = true
        startDragWatch()
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let devTools, let container = superview else { return }
        devTools.dragDivider(to: container.convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        guard dragging else { return }
        stopDragWatch()
        dragStartLayout = nil
        dragging = false
        devTools?.rememberLayout()
    }

    override func cancelOperation(_ sender: Any?) {
        if dragging { cancelDrag() } else { nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender) }
    }

    private func endDragWithoutRestoring() {
        stopDragWatch()
        dragStartLayout = nil
        dragging = false
    }

    func cancelDrag() {
        stopDragWatch()
        let saved = dragStartLayout
        dragStartLayout = nil
        guard dragging else { return }
        dragging = false
        if let saved, let devTools, devTools.layout.dock == saved.dock {
            devTools.layout.rightFraction = saved.rightFraction
            devTools.layout.bottomFraction = saved.bottomFraction
            devTools.tab?.container.layoutContent()
        }
    }

    private func startDragWatch() {
        stopDragWatch()
        dragKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            guard let self, self.dragging, event.keyCode == 53 else { return event }
            self.cancelDrag()
            return nil
        }
        let names: [Notification.Name] = [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification]
        dragFocusObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let target = note.object as? NSWindow, noteName = note.name
                MainActor.assumeIsolated { // main-proof: observer on queue: .main
                    if let self, self.dragLostFocus(noteName, target: target) { self.cancelDrag() }
                }
            }
        }
    }

    private func dragLostFocus(_ name: Notification.Name, target: NSWindow?) -> Bool {
        if name == NSApplication.didResignActiveNotification { return true }
        guard let myWindow = window, let target else { return false }
        let inFamily = target === myWindow || target.parent === myWindow || myWindow.parent === target
        return name == NSWindow.didResignKeyNotification ? inFamily : !inFamily
    }

    private func stopDragWatch() {
        if let dragKeyMonitor { NSEvent.removeMonitor(dragKeyMonitor) }
        dragKeyMonitor = nil
        for observer in dragFocusObservers { NotificationCenter.default.removeObserver(observer) }
        dragFocusObservers.removeAll()
    }

    /// The dock side choices (CEF runs DevTools with docking off, so its
    /// own three-dot menu has none). Each row runs a palette action (``command(for:)``, Close
    /// `devtools.close`).
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let tab = devTools?.tab else { return nil }
        let menu = NSMenu()
        for (title, dock) in [(Strings.devToolsDockLeft, BrowserDevToolsDock.left), (Strings.devToolsDockBottom, .bottom),
                              (Strings.devToolsDockRight, .right), (Strings.devToolsUndock, .window)] {
            let item = NSMenuItem(title: title, action: #selector(dockItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = dock.rawValue
            item.state = tab.devTools.dock == dock ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let close = NSMenuItem(title: Strings.devToolsClose, action: #selector(closeItem(_:)), keyEquivalent: "")
        close.target = self
        menu.addItem(close)
        return NSMenu.withoutSystemItems(menu)
    }

    @objc private func dockItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let dock = BrowserDevToolsDock(rawValue: raw) else { return }
        run(Self.command(for: dock))
    }

    @objc private func closeItem(_ sender: NSMenuItem) {
        run(.close)
    }

    /// The palette's Developer Tools action a dock row is: Dock to Left, Dock to Bottom
    /// (`devtools.openDocked`), Dock to Right and Undock (`devtools.openInWindow`).
    nonisolated static func command(for dock: BrowserDevToolsDock) -> WebDevToolsCommand {
        switch dock {
        case .left: .openDockedLeft
        case .bottom: .openDocked
        case .right: .openDockedRight
        case .window: .openInWindow
        }
    }

    /// A row runs its palette action through the tab's host (`BrowserTabIntent.devTools`), so the
    /// menu and the palette run one handler; a tab with no host yet moves its own DevTools.
    private func run(_ command: WebDevToolsCommand) {
        guard let tab = devTools?.tab else { return }
        if let delegate = tab.delegate { return delegate.browserTab(tab, didRequest: .devTools(command)) }
        if let placement = command.placement { devTools?.perform(placement) }
    }
}

extension CEFDevToolsDivider: PanePointerFollowing {
    func panePointerCursor(at point: NSPoint) -> NSCursor? { resizeCursor }
    func panePointerEntered(with event: NSEvent) { hovered = true }
    func panePointerMoved(with event: NSEvent) {}
    func panePointerExited(with event: NSEvent) { hovered = false }
}
