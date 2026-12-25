public import AppKit; public import CmuxNextSettings
import CmuxNextDesign
public import CmuxNextPages
import Foundation

extension PageDescriptor {
    /// The unified draggable Add a Device & Pair Another Machine React sheet
    /// (`webviews/src/pages/add-device`), following CloudPricingSheet's transparent glass shell.
    public static let addDevice = PageDescriptor(
        id: "cmux.add-device",
        resource: "add-device",
        namespaces: ["cmux.addDevice."]
    )
}

/// Hosts the unified Add a Device & Pair Another Machine React page inside a borderless,
/// draggable 20px continuous glass floating panel (mirrors ``CloudPricingSheet``).
@MainActor
final class AddDeviceSheet {
    static let sheetWidth: CGFloat = 424
    static let initialHeight: CGFloat = 340
    static let cornerRadius: CGFloat = 20

    private static let engineOptions = PageEngineOptions(requiresWebKit: .transparentOverlay)

    private let provider: AddDevicePageProvider
    private var panel: AddDeviceSheetPanel?
    private var page: PageWebView?

    init(
        model: AddDeviceModel,
        inviteModel: PairInviteModel?,
        personBacksGesture: (@MainActor (TimeInterval) -> Bool)? = nil
    ) {
        provider = AddDevicePageProvider(
            model: model,
            inviteModel: inviteModel,
            personBacksGesture: personBacksGesture
        )
        provider.onReady = { [weak self] height in
            self?.panel?.resize(to: height)
        }
        provider.onClose = { [weak self] in
            self?.dismiss()
        }
    }

    var isShown: Bool { panel?.isVisible == true }

    /// Opens the sheet on Add a Device (or a specific way). Returns false only when the React page
    /// bundle is unavailable (unit tests without page resources).
    @discardableResult
    func presentHome(way: AddDeviceWay?, over window: NSWindow?) -> Bool {
        provider.openHome(way: way)
        return showPanel(over: window)
    }

    /// Opens the sheet directly on Pair Another Machine (Command-First).
    @discardableResult
    func presentPairInvite(over window: NSWindow?) -> Bool {
        provider.openPairInvite(fromHome: false)
        return showPanel(over: window)
    }

    /// Closes the sheet and stops any active pairing socket while keeping the prewarmed panel fast
    /// to reopen.
    func dismiss() {
        provider.sheetClosed()
        panel?.orderOut(nil)
    }

    private func showPanel(over window: NSWindow?) -> Bool {
        if let panel, let page {
            panel.present(over: window)
            page.focusPage()
            return true
        }
        guard let page = PageWebView(
            descriptor: .addDevice,
            routes: [PageRoute(prefix: "cmux.addDevice.", provider: provider)],
            options: Self.engineOptions
        ) else {
            return false
        }
        let panel = AddDeviceSheetPanel(
            page: page,
            size: CGSize(width: Self.sheetWidth, height: Self.initialHeight)
        )
        panel.onCancel = { [weak self] in self?.dismiss() }
        self.page = page
        self.panel = panel
        panel.present(over: window)
        page.focusPage()
        return true
    }
}

/// Borderless draggable glass floating panel framing the unified Add a Device React page.
/// Conforms to ``WindowMovesByBackground`` so ``PageTitleRowPress`` natively drags the panel from
/// its header or any empty background space.
@MainActor
final class AddDeviceSheetPanel: NSPanel, WindowMovesByBackground, NSWindowDelegate {
    var onCancel: (() -> Void)?
    private var placedByPerson = false
    private var isPlacing = false

    init(page: PageWebView, size: CGSize) {
        let initialWindowRect = PopupStyle.standard.windowFrame(forCard: NSRect(origin: .zero, size: size))
        super.init(
            contentRect: NSRect(origin: .zero, size: initialWindowRect.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        ThemeScope.app.adopt(self)
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        setAccessibilityIdentifier("cmux.addDeviceCard")
        delegate = self

        let glass = Glass.makeSurface(
            .sheet,
            content: page,
            cornerRadius: AddDeviceSheet.cornerRadius,
            activeLook: CmuxFloatingDialogPanel.appActiveLook
        )
        glass.samplesBehindWindow = true
        // Clear borderless floating panels on macOS 26 draw a rectangular window rim when
        // `hasShadow = true`. Adopting `PopupStyle` turns off the system window shadow, gives
        // Liquid Glass clear margin around the 20px rounded card, and keeps shaped shadows on
        // pre-macOS 26 vibrancy.
        let host = adoptPopupStyle(card: glass)
        host.cornerRadius = AddDeviceSheet.cornerRadius
        setContentSize(initialWindowRect.size)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func windowDidMove(_ notification: Notification) {
        if !isPlacing, isVisible {
            placedByPerson = true
        }
    }

    func present(over window: NSWindow?) {
        let anchor = window ?? NSApp.keyWindow ?? NSApp.mainWindow
        let cardSize = PopupStyle.standard.cardFrame(inWindow: frame).size
        let screen = anchor?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: cardSize)
        placedByPerson = false
        isPlacing = true
        let cardFrame = Self.placement(size: cardSize, over: anchor?.frame, in: visible)
        setFrame(PopupStyle.standard.windowFrame(forCard: cardFrame), display: true)
        isPlacing = false
        orderFrontRegardless()
        WindowActivation.show(self, .raise)
    }

    func resize(to contentHeight: CGFloat) {
        let clamped = min(max(ceil(contentHeight), 160), 640)
        let currentCard = PopupStyle.standard.cardFrame(inWindow: frame)
        guard abs(currentCard.height - clamped) >= 1 else { return }
        let screen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? currentCard
        let top = currentCard.maxY
        let x = placedByPerson
            ? min(max(currentCard.minX, visible.minX), visible.maxX - AddDeviceSheet.sheetWidth)
            : min(max(currentCard.midX - AddDeviceSheet.sheetWidth / 2, visible.minX), visible.maxX - AddDeviceSheet.sheetWidth)
        let y = max(top - clamped, visible.minY)
        let nextCard = NSRect(x: x, y: y, width: AddDeviceSheet.sheetWidth, height: clamped)
        isPlacing = true
        setFrame(PopupStyle.standard.windowFrame(forCard: nextCard), display: true)
        isPlacing = false
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }

    private static func placement(size: CGSize, over parent: NSRect?, in visible: NSRect) -> NSRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        let anchor = parent ?? visible
        let x = min(max(anchor.midX - width / 2, visible.minX), visible.maxX - width)
        let top = min(anchor.maxY, visible.maxY) - CmuxFloatingDialogPanel.anchorTopInset
        return NSRect(x: x, y: min(max(top - height, visible.minY), visible.maxY - height), width: width, height: height)
    }
}
