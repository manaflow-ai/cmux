import AppKit

/// The windows AppKit opens for a helper's view beside the pane's own: a popover (`NSPopover`, SwiftUI's `.popover`),
/// a sheet (`beginSheet`, `.sheet`, and an alert or confirmation dialog run as one: `beginSheetModal`, `.alert`,
/// `.confirmationDialog`) and a modal panel (`NSAlert.runModal()`, `NSApp.runModal(for:)`). Left alone they open
/// behind cmux's window, placed by the helper's hidden window (the size of a screen), and take no input. This puts
/// each over the pane, as a menu the helper opens is:
///
/// - **Above cmux's window.** The pane's hidden window goes to the menu level while it has such a window, and each of
///   them with it (a popover and a sheet are its child windows).
/// - **Inside the pane.** A popover stays where AppKit anchored it, moved only as far as it takes to lie inside the
///   pane; a sheet and a modal panel are centered in the pane. A window larger than the pane keeps its top left in it.
///   They are the pane window's children or placed again each pass, so they follow the pane when cmux's window moves.
/// - **Input from cmux, never the window server.** Each ignores the real pointer, as the pane's window does, so the
///   person's click still lands in cmux, which sends it here; ``RemoteLayerInput`` hands it to the window under that
///   point. The helper never becomes the active app, cmux keeps the keyboard, and a build in Preview gets no input.
///   That is also why they stay inside the pane: cmux forwards only what happens over it.
/// - **Gone when the pane is.** While the pane is not shown, cmux has something of its own over it, or cmux is not the
///   active app (``presentable``), they are transparent, and a popover that closes on outside clicks is closed.
///
/// The windows are found by asking AppKit each time the main run loop is about to wait (the pane window's sheets and
/// child windows, the application's modal window): a few pointers read per pass, and none while the helper is idle.
@MainActor
final class RemoteLayerOverlays: NSObject {
    enum Kind: Equatable {
        /// A child window of the pane's: a popover.
        case attached
        /// A sheet on the pane's window or on another overlay.
        case sheet
        /// The application's modal window.
        case modal
    }

    private let pane: RemoteLayerWindow
    /// The pane's rect on screen.
    private let paneRect: @MainActor () -> NSRect
    /// The overlay windows on screen, the one in front last.
    private(set) var windows: [NSWindow] = []
    private var kinds: [ObjectIdentifier: Kind] = [:]
    /// The popovers shown since the helper started (weak), to close the ones that close on outside clicks.
    private let popovers = NSHashTable<NSPopover>.weakObjects()
    private var observer: CFRunLoopObserver?
    /// The set of overlays, or which one has the keyboard, changed.
    var onChange: (@MainActor () -> Void)?

    /// The person can see the pane (cmux's `visibility`; a cmux that never sends it shows the pane).
    var shown = true { didSet { if shown != oldValue { stateChanged() } } }
    /// cmux shows something of its own over the pane.
    var covered = false { didSet { if covered != oldValue { stateChanged() } } }

    /// Before Core Animation's commit of the pass (2,000,000), so a new overlay is placed before it first shows.
    static let order: CFIndex = 1_999_000

    init(pane: RemoteLayerWindow, paneRect: @escaping @MainActor () -> NSRect) {
        self.pane = pane
        self.paneRect = paneRect
        super.init()
    }

    /// Starts watching for overlays (``RemoteLayerHelper/start(listen:admitting:)``).
    func start() {
        guard observer == nil else { return }
        weak var weakSelf: RemoteLayerOverlays?
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, Self.order) { _, _ in
            // main-proof: the observer is added to the main run loop only (below), so it runs on the main thread
            MainActor.assumeIsolated { weakSelf?.sync() }
        }
        weakSelf = self
        self.observer = observer
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        NotificationCenter.default.addObserver(self, selector: #selector(popoverWillShow(_:)), name: NSPopover.willShowNotification, object: nil)
    }

    /// AppKit posts it on the main thread, where it shows popovers.
    @objc private func popoverWillShow(_ note: Notification) {
        if let popover = note.object as? NSPopover { popovers.add(popover) }
    }

    isolated deinit {
        if let observer { CFRunLoopObserverInvalidate(observer) }
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: State

    /// Whether overlays may show now: the pane is shown, cmux has nothing over it, and cmux is the active app with the
    /// pane's window in front (they sit at the menu level, above every app's windows).
    var presentable: Bool { shown && !covered && pane.hostActive }

    /// The overlay that takes the pane's keys: the one in front that can be key.
    var keyTarget: NSWindow? { windows.last { $0.canBecomeKey } }

    /// A sheet or a modal panel is up: the pane's own view takes no input, as a window under a sheet takes none.
    var blocksPane: Bool { windows.contains { kinds[ObjectIdentifier($0)] != .attached } }

    /// The overlay in front at `screen`, or nil.
    func window(at screen: NSPoint) -> NSWindow? {
        guard presentable else { return nil }
        return windows.last { $0.frame.contains(screen) }
    }

    /// The content views of the overlays, for the accessibility tree.
    var contentViews: [NSView] { presentable ? windows.compactMap(\.contentView) : [] }

    // MARK: Finding and placing

    /// The overlays AppKit has on screen now, the one in front last.
    func current() -> [(window: NSWindow, kind: Kind)] {
        var found: [(window: NSWindow, kind: Kind)] = []
        func add(_ window: NSWindow, _ kind: Kind) {
            guard window !== pane, window.isVisible, !(window is RemoteLayerWindow), !found.contains(where: { $0.window === window }) else { return }
            found.append((window, kind))
            descend(window)
        }
        func descend(_ parent: NSWindow) {
            for child in parent.childWindows ?? [] where !parent.sheets.contains(child) { add(child, .attached) }
            for sheet in parent.sheets { add(sheet, .sheet) }
        }
        descend(pane)
        if let modal = NSApp.modalWindow { add(modal, .modal) }
        return found
    }

    /// Takes in new overlays, places every one, and shows or hides them.
    func sync() {
        let found = current()
        let ids = found.map { ObjectIdentifier($0.window) }
        let changed = ids != windows.map(ObjectIdentifier.init)
        guard changed || !found.isEmpty else { return }
        let known = Set(kinds.keys)
        let before = keyTarget
        windows = found.map(\.window)
        kinds = Dictionary(uniqueKeysWithValues: found.map { (ObjectIdentifier($0.window), $0.kind) })
        let presentable = presentable
        let rect = paneRect()
        for (window, kind) in found {
            if !known.contains(ObjectIdentifier(window)) { adopt(window) }
            let frame = Self.place(window.frame, kind: kind, in: rect)
            if abs(frame.minX - window.frame.minX) > 0.5 || abs(frame.minY - window.frame.minY) > 0.5 { window.setFrameOrigin(frame.origin) }
            if window.level != .popUpMenu { window.level = .popUpMenu }
            // Asserted each pass: AppKit fades a popover in by its alpha.
            if !presentable, window.alphaValue != 0 { window.alphaValue = 0 }
        }
        let level: NSWindow.Level = found.isEmpty ? .normal : .popUpMenu
        if pane.level != level { pane.level = level }
        let key = keyTarget
        RemoteLayerOverlayKeying.key = key
        RemoteLayerOverlayKeying.hostKey = pane.hostFocused && pane.hostActive
        pane.keyOverlay = key
        if changed || key !== before { onChange?() }
    }

    private func adopt(_ window: NSWindow) {
        // The person's pointer stays cmux's: cmux sends what it does over the pane (``RemoteLayerInput``).
        window.ignoresMouseEvents = true
        // The helper is never the active app.
        (window as? NSPanel)?.hidesOnDeactivate = false
        RemoteLayerOverlayKeying.adopt(window)
        // A window that becomes key gives its first responder to its initial one; this one never does for real.
        if window.firstResponder === window, let first = window.initialFirstResponder { window.makeFirstResponder(first) }
    }

    /// Where an overlay with `frame` goes for a pane at `pane` (screen coordinates): a sheet or a modal panel
    /// centered, an attached window where it is, each moved to lie inside the pane; one wider or taller than the pane
    /// keeps its left or top edge at the pane's.
    static func place(_ frame: NSRect, kind: Kind, in pane: NSRect) -> NSRect {
        var placed = frame
        if kind != .attached {
            placed.origin = NSPoint(x: (pane.midX - frame.width / 2).rounded(), y: (pane.midY - frame.height / 2).rounded())
        }
        placed.origin.x = frame.width <= pane.width ? min(max(placed.minX, pane.minX), pane.maxX - frame.width) : pane.minX
        placed.origin.y = frame.height <= pane.height ? min(max(placed.minY, pane.minY), pane.maxY - frame.height) : pane.maxY - frame.height
        return placed
    }

    // MARK: Going away

    /// The pane's state changed (shown, covered, active): overlays show or hide, and with the pane gone the popovers
    /// that close on outside clicks close.
    func stateChanged() {
        let presentable = presentable
        if !presentable { closeTransient() }
        for window in windows { window.alphaValue = presentable ? 1 : 0 }
        RemoteLayerOverlayKeying.hostKey = pane.hostFocused && pane.hostActive
        sync()
    }

    /// Closes the popovers that close when the person turns elsewhere (`.transient` and `.semitransient`): a click in
    /// the pane outside them, the pane losing the keyboard, moving, resizing or leaving the screen.
    func closeTransient() {
        for popover in popovers.allObjects where popover.isShown && popover.behavior != .applicationDefined {
            popover.performClose(nil)
        }
    }
}
