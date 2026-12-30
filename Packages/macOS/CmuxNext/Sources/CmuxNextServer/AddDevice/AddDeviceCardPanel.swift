public import AppKit
import CmuxNextDesign

/// The Add Device card's panel: a floating neutral Settings Phase 1 glass sheet near the top
/// center of the cmux window, on every Space and over full screen, never activating the app.
/// Escape dismisses the sheet and Return runs the current screen's primary action.
@MainActor
final class AddDeviceCardPanel: NSPanel {
    let model: AddDeviceModel
    let content: AddDeviceView
    private let glass: OverlaySurfaceView
    private var appliedPresentFrame: NSRect?
    private var appliedActualFrame: NSRect?
    private(set) var presentFrameWriteCount = 0
    private(set) var fitFrameWriteCount = 0

    init(model: AddDeviceModel) {
        self.model = model
        content = AddDeviceView(model: model)
        let host = NSView()
        host.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            content.topAnchor.constraint(equalTo: host.topAnchor),
            content.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        let corner = Metrics.buttonContainer(padding: Metrics.dialogPadding).outerRadius
        glass = Glass.makeSurface(.sheet, content: host, cornerRadius: corner, activeLook: CmuxFloatingDialogPanel.appActiveLook)
        glass.samplesBehindWindow = true
        glass.translatesAutoresizingMaskIntoConstraints = true
        glass.autoresizingMask = [.width, .height]
        super.init(contentRect: NSRect(origin: .zero, size: NSSize(width: AddDeviceView.width, height: 240)),
                   styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: true)
        ThemeScope.app.adopt(self)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        setAccessibilityIdentifier("cmux.addDeviceCard")
        contentView = glass
        content.onClose = { [weak self] in self?.orderOut(nil) }
        content.onResize = { [weak self] size in self?.fit(size) }
        content.onScreenChange = { [weak self] in self?.focusInitialIfVisible() }
    }

    override var canBecomeKey: Bool { true }

    /// The card got the focus (the person came back from the new machine's terminal): the one-line
    /// join reads the machine list once (``MachineJoinLineModel/refresh()``); nothing polls it.
    override func becomeKey() {
        super.becomeKey()
        guard let join = model.joinLine, join.line != nil else { return }
        // task-owner: one list read per focus; the model drops it once the line is gone.
        Task { await join.refresh() }
    }
    override var canBecomeMain: Bool { false }

    /// Shows the card over `window` and gives it the keys (Add Device is always opened by a person).
    func present(over window: NSWindow?) {
        let behavior: NSWindow.AnimationBehavior = Motion.overlays.animatesMovement ? .utilityWindow : .none
        if animationBehavior != behavior { animationBehavior = behavior }
        content.layoutSubtreeIfNeeded()
        let size = content.fittingSize
        let screen = window?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: size)
        applyPresentFrame(Self.placement(size: size, over: window?.frame, in: visible))
        WindowActivation.show(self, .raise)
        focusInitialIfVisible()
    }

    func applyPresentFrame(_ target: NSRect) {
        if appliedPresentFrame == target, appliedActualFrame == frame { return }
        setFrame(target, display: false)
        appliedPresentFrame = target
        appliedActualFrame = frame
        presentFrameWriteCount += 1
    }

    /// Horizontally centered on `parent`, its top 56 pt below the parent's top, kept inside `visible`; with no
    /// parent, the top center of `visible`.
    static func placement(size: CGSize, over parent: NSRect?, in visible: NSRect) -> NSRect {
        let width = min(size.width, visible.width), height = min(size.height, visible.height)
        let anchor = parent ?? visible
        let x = min(max(anchor.midX - width / 2, visible.minX), visible.maxX - width)
        let top = min(anchor.maxY, visible.maxY) - CmuxFloatingDialogPanel.anchorTopInset
        return NSRect(x: x, y: min(max(top - height, visible.minY), visible.maxY - height), width: width, height: height)
    }

    override func cancelOperation(_ sender: Any?) {
        if model.perform(.cancel) { orderOut(nil) }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if flags == .command, event.charactersIgnoringModifiers == "[", model.screen != .home {
            _ = model.perform(.back)
            return true
        }
        if (event.keyCode == 36 || event.keyCode == 76),
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            if firstResponder is AddDeviceActionRow || firstResponder is NSTextView {
                return super.performKeyEquivalent(with: event)
            }
            if content.performPrimaryAction() { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    private func focusInitialIfVisible() {
        guard isVisible else { return }
        content.focusInitialIfNeeded()
    }

    /// Grows or shrinks downward, keeping the top edge where the person saw it.
    func fit(_ size: NSSize) {
        guard size.height > 0, abs(size.height - frame.height) > 0.5 || abs(size.width - frame.width) > 0.5 else { return }
        let top = frame.maxY
        setFrame(NSRect(x: frame.midX - size.width / 2, y: top - size.height, width: size.width, height: size.height), display: true)
        appliedPresentFrame = frame
        appliedActualFrame = frame
        fitFrameWriteCount += 1
    }
}
