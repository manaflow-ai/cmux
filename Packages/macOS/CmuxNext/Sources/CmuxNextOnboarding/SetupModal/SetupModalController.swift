public import AppKit
import CmuxNextDesign
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups

/// Keep the host's top row draggable without letting a press reach a tab or sidebar control.
/// The overlay can live in the host window or in a separate child panel.
final class SetupModalContainer: NSView {
    static let titlebarHeight: CGFloat = 38
    weak var hostWindow: NSWindow?

    override func mouseDown(with event: NSEvent) {
        guard let hostWindow, let window, hostWindow.attachedSheet == nil,
              !event.modifierFlags.contains(.control),
              convert(event.locationInWindow, from: nil).y >= bounds.maxY - Self.titlebarHeight,
              let press = WindowOverlayHost.relocated(event, to: hostWindow, screen: window.convertPoint(toScreen: event.locationInWindow)),
              WindowTitlebar.trafficLightsFrame(in: hostWindow)?.contains(press.locationInWindow) != true else { return }
        WindowTitlebar.handleMouseDown(press, in: hostWindow)
    }
}

/// Setup renders below the titlebar, but owns input across the whole host window.
@MainActor
public final class SetupModalController {
    public let state: SetupModalState
    public private(set) var isPresented = false
    public var onClose: ((Bool) -> Void)?

    // Matches the bottom-aligned .sm-peek-wrap in setupModal.css.
    private static let peekRegionHeight: CGFloat = 112
    private static let peekPillHitSize = NSSize(width: 300, height: 46)
    private static let revealLimit: Duration = .milliseconds(500)
    // A cold WebKit process must load the page and its artwork before showing
    // the first window. A failed process must never strand a hidden window.
    private static let launchRevealLimit: Duration = .seconds(4)

    private weak var hostWindow: NSWindow?
    private var launchAlpha: CGFloat?
    fileprivate var onWelcomePainted: (() -> Void)?
    private var overlayHandle: OverlayHandle?
    private var containerView: NSView?
    private var page: PageWebView?
    private var helperPanels: ComputerUseHelperPanels?
    private var fullDiskAccessPanel: HelperDragPanel?
    private var safariRecheck: Task<Void, Never>?
    private var didFinish = false
    fileprivate private(set) var didPresent = false
    private let revealDeadline = DemandTimer(owner: "onboarding.setup-modal.reveal")
    private let overlayProcess = PageOverlayProcess(pagesPerProcess: 2)

    public init(
        model: OnboardingModel,
        mobileQRURL: String? = nil
    ) {
        self.state = SetupModalState(model: model, mobileQRURL: mobileQRURL)
        self.state.onRequestClose = { [weak self] completed in
            // A response from the page also confirms it appeared, even when
            // WebKit has not delivered the first-frame notification yet.
            self?.recordFirstPaint()
            self?.dismiss(completed: completed)
        }
        self.state.onPeekChange = { [weak self] _ in
            self?.relayoutOverlay()
        }
        self.state.onFullDiskAccessHelp = { [weak self] helper in
            self?.setFullDiskAccessHelp(helper)
        }
    }

    /// Mounts the Checklist Rail Onboarding Modal inside `window`.
    public func present(in window: NSWindow) {
        if isPresented, hostWindow === window {
            page?.focusPage()
            return
        }
        if isPresented { dismiss(completed: false) }

        didFinish = false
        isPresented = true
        hostWindow = window

        let region = overlayRegion(in: window)
        let provider = SetupModalPageProvider(state: state)
        let options = PageEngineOptions(fullFrameRate: false, requiresWebKit: .transparentOverlay, acceptsFirstMouse: true)
        guard let page = PageWebView(
            descriptor: .onboarding,
            routes: [PageRoute(prefix: "cmux.onboarding.", provider: provider)],
            options: options,
            overlayProcess: overlayProcess
        ) else {
            isPresented = false
            hostWindow = nil
            finishOnce(completed: false)
            return
        }
        page.followsUIScale = false
        page.frame = NSRect(x: 0, y: 0, width: region.width, height: region.height - SetupModalContainer.titlebarHeight)
        page.autoresizingMask = [.width, .height]
        self.page = page

        let container = SetupModalContainer(frame: NSRect(origin: .zero, size: region.size))
        container.hostWindow = window
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.addSubview(page)
        self.containerView = container

        helperPanels = ComputerUseHelperPanels(model: state.model.computerUse, window: window)
        helperPanels?.onForward = { [weak self] in self?.focusSetup() }

        var overlayOptions = OverlayOptions(
            kind: .dialog,
            anchor: region,
            isModal: true,
            dismissOnEscape: true,
            dimsContent: false,
            passesThroughClicks: false,
            layer: .modal
        )
        // WebKit draws the scrim right to the window edges and centers the card itself.
        overlayOptions.pinsToAnchor = true
        overlayOptions.mouseRect = mouseRect(in: region.size)
        // Let the entrance animation finish behind the window while it loads.
        // The welcome and the workspace then appear in the same frame.
        let launching = state.upgradingClassic && !window.isVisible && !page.hasPainted
        overlayOptions.holdsEntrance = !page.hasPainted && !launching
        if launching {
            launchAlpha = window.alphaValue
            window.alphaValue = 0
        }
        let host = WindowOverlayHost.host(for: window)
        let handle = host.present(container, options: overlayOptions)
        handle.onWindowGeometryChange = { [weak self] in
            self?.relayoutOverlay()
        }
        handle.onDismiss = { [weak self] in
            self?.handleOverlayDismissed()
        }
        overlayHandle = handle
        didPresent = !state.upgradingClassic

        if !page.hasPainted {
            page.whenPainted { [weak self] in
                self?.reveal()
                self?.recordFirstPaint()
            }
            let deadline = launching ? Self.launchRevealLimit : Self.revealLimit
            revealDeadline.schedule(after: deadline) { @MainActor [weak self] in self?.reveal() }
        } else {
            recordFirstPaint()
        }

        state.start()
        page.focusPage()
    }

    public func windowBecameKey(_ window: NSWindow?) {
        guard isPresented, let window, window === hostWindow else { return }
        focusSetup()
        state.windowBecameKey()
    }

    private func focusSetup() {
        guard overlayHandle?.isTopModal == true, hostWindow?.attachedSheet == nil,
              let page, let target = page.window, target.attachedSheet == nil else { return }
        if target !== hostWindow, target.isVisible, !target.isKeyWindow { FocusRoute(.person, "resume setup after permission sheet").makeKey(target) }
        if (target.firstResponder as? NSView)?.isDescendant(of: page) != true { page.focusPage() }
    }

    /// The web view can be hosted in the shell or its overlay panel. Keep
    /// other windows and native permission sheets on their own input paths.
    package func ownsInput(in window: NSWindow) -> Bool {
        guard isPresented, overlayHandle?.isTopModal == true, let hostWindow,
              hostWindow.attachedSheet == nil, window.sheetParent == nil, window.attachedSheet == nil else { return false }
        return window === hostWindow || window === page?.window ||
            (window.parent === hostWindow && WindowOverlayHost.isPageWindow(window))
    }

    /// Bypass workspace bindings before the dispatcher gets to them. AppKit
    /// still delivers navigation, Return and Escape to the setup page.
    package func consumesKeyDown(_ event: NSEvent, in window: NSWindow) -> Bool {
        if event.modifierFlags.contains(.command) {
            let key = event.charactersIgnoringModifiers?.lowercased()
            return key != "q" && key != "h" && key != "m"
        }
        focusSetup()
        guard let page, let target = page.window,
              (target.firstResponder as? NSView)?.isDescendant(of: page) == true else { return true }
        guard target !== window else { return false }
        overlayHandle?.forwardKeyDown(event, to: target)
        return true
    }

    public func dismiss(completed: Bool) {
        guard isPresented || !didFinish else { return }
        revealDeadline.cancel()
        isPresented = false
        tearDownHelpers()
        let handle = overlayHandle
        overlayHandle = nil
        handle?.onDismiss = nil
        handle?.dismiss()
        page?.close()
        page = nil
        containerView = nil
        hostWindow = nil
        state.stop()
        finishOnce(completed: completed)
    }

    private func recordFirstPaint() {
        guard isPresented else { return }
        didPresent = true
        onWelcomePainted?()
        onWelcomePainted = nil
    }

    private func restoreLaunchWindow() {
        if let launchAlpha { hostWindow?.alphaValue = launchAlpha }
        launchAlpha = nil
    }

    private func reveal() {
        revealDeadline.cancel()
        overlayHandle?.beginEntrance()
        restoreLaunchWindow()
        page?.focusPage()
    }

    private func handleOverlayDismissed() {
        guard !didFinish else { return }
        revealDeadline.cancel()
        isPresented = false
        tearDownHelpers()
        overlayHandle = nil
        page?.close()
        page = nil
        containerView = nil
        hostWindow = nil
        state.stop()
        finishOnce(completed: false)
    }

    private func setFullDiskAccessHelp(_ helper: URL?) {
        safariRecheck?.cancel()
        safariRecheck = nil
        fullDiskAccessPanel?.orderOut(nil)
        fullDiskAccessPanel = nil
        guard let helper, isPresented, let hostWindow,
              ComputerUseHelperPanels.showsPanel(noActivate: WindowPlacement.noActivate) else { return }
        let panel = HelperDragPanel(target: .fullDiskAccess(helper: helper), onBack: { [weak self] in
            self?.setFullDiskAccessHelp(nil)
            self?.helperPanels?.bringForward()
        }, onDrop: { [weak self] in
            self?.checkDroppedSafariHelper()
        }, onLost: { [weak self] in
            self?.setFullDiskAccessHelp(nil)
        })
        fullDiskAccessPanel = panel
        panel.show(on: hostWindow.screen)
    }

    private func checkDroppedSafariHelper() {
        guard let panel = fullDiskAccessPanel, state.step == .importData else { return }
        safariRecheck?.cancel()
        // task-owner: dismissing or replacing the drag guide cancels this check.
        safariRecheck = Task { [weak self, weak panel, importer = state.model.importer] in
            guard await importer.waitForSafariAccess(), !Task.isCancelled, let self, let panel,
                  fullDiskAccessPanel === panel, state.step == .importData else { return }
            // Never take focus from another app the user switched to while waiting.
            let inSettings = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences"
            setFullDiskAccessHelp(nil)
            if inSettings { helperPanels?.bringForward() }
        }
    }

    private func tearDownHelpers() {
        restoreLaunchWindow()
        setFullDiskAccessHelp(nil)
        helperPanels?.hidePanel()
        helperPanels = nil
    }

    private func finishOnce(completed: Bool) {
        guard !didFinish else { return }
        didFinish = true
        onClose?(completed)
    }

    private func relayoutOverlay() {
        guard isPresented, let window = hostWindow, let handle = overlayHandle, let container = containerView else { return }
        // Resizing the WebKit surface for Peek would put the old pill at the
        // top left for one frame when returning. Only a window resize changes it.
        let region = overlayRegion(in: window)
        if container.frame.size != region.size {
            container.setFrameSize(region.size)
        }
        handle.update(anchor: region, modalRegion: nil, mouseRect: mouseRect(in: region.size))
    }

    private func mouseRect(in size: NSSize) -> NSRect {
        guard state.isPeekingWorkspace else { return NSRect(origin: .zero, size: size) }
        let width = min(Self.peekPillHitSize.width, size.width)
        let height = min(Self.peekPillHitSize.height, size.height)
        return NSRect(
            x: round((size.width - width) * 0.5),
            y: round((Self.peekRegionHeight - height) * 0.5),
            width: width,
            height: height
        )
    }

    private func overlayRegion(in window: NSWindow) -> NSRect {
        let bounds = window.contentView?.bounds ?? NSRect(origin: .zero, size: window.frame.size)
        return NSRect(x: 0, y: 0, width: bounds.width, height: max(240 + SetupModalContainer.titlebarHeight, bounds.height))
    }

}

/// Owns one in-window setup and records dismissal only after presentation.
@MainActor
public final class SetupModalPresenter {
    public private(set) var controller: SetupModalController?

    public init() {}

    public func classicSwitch(in window: NSWindow, available: Bool,
                              perform: @escaping @MainActor () async -> String?) -> (@MainActor () async -> String?)? {
        guard available else { return nil }
        return { [weak window] in
            guard let window else { return nil }
            #if DEBUG
            // Exercise confirmation in Onboarding Paths without downloading or replacing an app.
            let spec = CmuxDialogSpec(usesTransientMaterial: false, title: "Switch back to cmux Classic?",
                                      lines: ["This preview keeps your workspaces open. No app will be installed."],
                                      buttons: [.cancel("Cancel"), CmuxDialogButton(id: "preview", title: "Preview switch", role: .default)],
                                      identifier: "cmux.onboarding.preview-classic")
            let result = await CmuxDialogCenter.shared.present(spec, in: .window(window))
            return result.button == "preview" ? "Preview complete. You’re still in cmux v2." : nil
            #else
            return await perform()
            #endif
        }
    }

    public func noteQuitDuringDemo(immersivePresented: Bool, defaults: UserDefaults) {
        if immersivePresented { FirstLaunchOnboarding(defaults: defaults).markDemoFinished() }
    }

    public func show(
        in window: NSWindow?,
        defaults: UserDefaults,
        mobileQRURL: String?,
        cookieSyncGate: OnboardingCookieSyncGate? = nil,
        upgradingClassic: Bool = false,
        onSwitchToClassic: (@MainActor () async -> String?)? = nil,
        prepareClassicSetup: (@MainActor () async -> Void)? = nil,
        onClose: (@MainActor (Bool) -> Void)? = nil,
        makeModel: () -> OnboardingModel
    ) {
        if let existing = controller, existing.isPresented { return }
        guard let window else { return }
        cookieSyncGate?.setHeldForImmersive(true)
        let modal = SetupModalController(model: makeModel(), mobileQRURL: mobileQRURL)
        if upgradingClassic {
            modal.onWelcomePainted = { FirstLaunchOnboarding(defaults: defaults).recordClassicWelcomeShown() }
            modal.state.prepareClassicSetup = prepareClassicSetup
        }
        modal.state.upgradingClassic = upgradingClassic
        modal.state.onSwitchToClassic = onSwitchToClassic
        modal.onClose = { [weak self] _ in
            let didPresent = self?.controller?.didPresent == true
            if didPresent, !upgradingClassic { FirstLaunchOnboarding(defaults: defaults).markSetupModalFinished() }
            onClose?(didPresent)
            self?.controller = nil
            cookieSyncGate?.setHeldForImmersive(false)
        }
        controller = modal
        modal.present(in: window)
    }

    public func close(completed: Bool = false) {
        controller?.dismiss(completed: completed)
    }

}
