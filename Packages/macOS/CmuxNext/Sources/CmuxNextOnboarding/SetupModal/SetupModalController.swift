public import AppKit
import CmuxNextDesign
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWakeups

/// Presents the standalone Checklist Rail Onboarding Modal directly INSIDE a real cmux `NSWindow`
/// using `WindowOverlayHost` so it renders above Chromium/Ghostty/WebKit panes while keeping the
/// window's native top titlebar strip (macOS traffic lights + full top-edge drag) completely accessible.
@MainActor
public final class SetupModalController {
    public let state: SetupModalState
    public private(set) var isPresented = false
    public var onClose: ((Bool) -> Void)?

    /// Height of the real cmux titlebar strip left completely uncovered so traffic lights and
    /// top-of-window dragging always work natively while the setup modal is open.
    private static let uncoveredTitlebarHeight: CGFloat = 38
    private static let peekPillSize = NSSize(width: 400, height: 112)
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
            self?.dismiss(completed: completed)
        }
        self.state.onPeekChange = { [weak self] _ in
            self?.relayoutOverlay()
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

        let region = overlayRegion(in: window, peeking: state.isPeekingWorkspace)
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
        page.frame = NSRect(origin: .zero, size: region.size)
        page.autoresizingMask = [.width, .height]
        self.page = page

        let container = NSView(frame: NSRect(origin: .zero, size: region.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.addSubview(page)
        self.containerView = container

        helperPanels = ComputerUseHelperPanels(model: state.model.computerUse, window: window)
        helperPanels?.onForward = { [weak self] in self?.page?.focusPage() }

        var overlayOptions = OverlayOptions(
            kind: .dialog,
            anchor: region,
            isModal: true,
            dismissOnEscape: true,
            dimsContent: false,
            passesThroughClicks: false,
            modalRegion: region,
            layer: .modal
        )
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
        state.windowBecameKey()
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

    private func tearDownHelpers() {
        restoreLaunchWindow()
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
        let peeking = state.isPeekingWorkspace
        let region = overlayRegion(in: window, peeking: peeking)
        container.setFrameSize(region.size)
        page?.frame = NSRect(origin: .zero, size: region.size)
        let mouseRect: NSRect
        if peeking {
            let hitW = min(Self.peekPillHitSize.width, region.width)
            let hitH = min(Self.peekPillHitSize.height, region.height)
            mouseRect = NSRect(
                x: round((region.width - hitW) * 0.5),
                y: round((region.height - hitH) * 0.5),
                width: hitW,
                height: hitH
            )
        } else {
            mouseRect = NSRect(origin: .zero, size: region.size)
        }
        handle.update(anchor: region, modalRegion: peeking ? nil : region, mouseRect: mouseRect)
    }

    private func overlayRegion(in window: NSWindow, peeking: Bool) -> NSRect {
        let bounds = window.contentView?.bounds ?? NSRect(origin: .zero, size: window.frame.size)
        if peeking {
            let w = min(Self.peekPillSize.width, max(260, bounds.width - 16))
            let h = Self.peekPillSize.height
            return NSRect(x: round((bounds.width - w) * 0.5), y: 4, width: w, height: h)
        }
        let usableHeight = max(240, bounds.height - Self.uncoveredTitlebarHeight)
        return NSRect(x: 0, y: 0, width: bounds.width, height: usableHeight)
    }

}

/// Owns one in-window setup and records dismissal only after presentation.
@MainActor
public final class SetupModalPresenter {
    public private(set) var controller: SetupModalController?

    public init() {}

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
            if didPresent { FirstLaunchOnboarding(defaults: defaults).markSetupModalFinished() }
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
