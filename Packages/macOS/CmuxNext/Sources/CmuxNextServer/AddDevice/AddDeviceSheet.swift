public import AppKit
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
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        ThemeScope.app.adopt(self)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        setAccessibilityIdentifier("cmux.addDeviceCard")
        delegate = self

        let glass = Glass.makeSurface(.sheet, cornerRadius: AddDeviceSheet.cornerRadius)
        glass.samplesBehindWindow = true
        glass.translatesAutoresizingMaskIntoConstraints = false
        page.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(page)

        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.addSubview(glass)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            page.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            page.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            glass.topAnchor.constraint(equalTo: root.topAnchor),
            glass.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        contentView = root
        setContentSize(size)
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
        let size = frame.size
        let screen = anchor?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(origin: .zero, size: size)
        placedByPerson = false
        isPlacing = true
        setFrame(Self.placement(size: size, over: anchor?.frame, in: visible), display: true)
        isPlacing = false
        orderFrontRegardless()
        WindowActivation.show(self, .raise)
    }

    func resize(to contentHeight: CGFloat) {
        let clamped = min(max(ceil(contentHeight), 160), 640)
        guard abs(frame.height - clamped) >= 1 else { return }
        let screen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? frame
        let top = frame.maxY
        let x = placedByPerson
            ? min(max(frame.minX, visible.minX), visible.maxX - AddDeviceSheet.sheetWidth)
            : min(max(frame.midX - AddDeviceSheet.sheetWidth / 2, visible.minX), visible.maxX - AddDeviceSheet.sheetWidth)
        let y = max(top - clamped, visible.minY)
        isPlacing = true
        setFrame(NSRect(x: x, y: y, width: AddDeviceSheet.sheetWidth, height: clamped), display: true)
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
