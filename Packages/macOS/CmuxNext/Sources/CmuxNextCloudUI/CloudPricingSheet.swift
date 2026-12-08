public import AppKit
import CmuxNextDesign
public import CmuxNextPages
import Foundation

extension PageDescriptor {
    /// The Cmd+Shift+P Cloud pricing sheet (webviews/src/pages/cloud-pricing), rendering the
    /// same Studio Cards React UI as the agent chat's no-plan dialog.
    public static let cloudPricing = PageDescriptor(
        id: "cmux.cloud-pricing",
        resource: "cloud-pricing",
        namespaces: ["cmux.cloudPricing."]
    )
}

/// The Cloud plans sheet presented over the active window for Cmd+Shift+P "Upgrade to cmux Pro".
/// Hosts the shared Studio Cards React page inside a borderless glass sheet panel so the palette
/// sheet and the chat's no-plan dialog stay pixel-identical.
@MainActor
public final class CloudPricingSheet {
    static let sheetWidth: CGFloat = 684
    static let initialHeight: CGFloat = 436
    static let cornerRadius: CGFloat = 20

    private static let engineOptions = PageEngineOptions(requiresWebKit: .transparentOverlay)

    private let subscribe: @MainActor (String) -> Void
    private let seeAll: @MainActor () -> Void
    private var panel: CloudPricingSheetPanel?
    private var page: PageWebView?
    private weak var parent: NSWindow?
    private var parentClose: (any NSObjectProtocol)?

    /// `subscribe`: opens a plan's checkout (`next_plus`, `next_pro`, `next_max`). `seeAll`: opens the pricing page.
    public init(subscribe: @escaping @MainActor (String) -> Void, seeAll: @escaping @MainActor () -> Void) {
        self.subscribe = subscribe
        self.seeAll = seeAll
    }

    public var isPresented: Bool { panel != nil && parent != nil }

    /// Shows the sheet on `window`, or brings it forward when it is on `window` already.
    @discardableResult
    public func present(in window: NSWindow) -> Bool {
        if isPresented, parent === window, let panel {
            panel.makeKey()
            page?.focusPage()
            return true
        }
        dismiss()
        let provider = CloudPricingPageProvider(
            onReady: { [weak self] height in
                self?.resize(to: height)
            },
            onSubscribe: { [weak self] plan in
                self?.subscribe(plan)
                self?.dismiss()
            },
            onSeeAll: { [weak self] in
                self?.seeAll()
                self?.dismiss()
            },
            onClose: { [weak self] in
                self?.dismiss()
            }
        )
        guard let page = PageWebView(
            descriptor: .cloudPricing,
            routes: [PageRoute(prefix: "cmux.cloudPricing.", provider: provider)],
            options: Self.engineOptions
        ) else {
            return false
        }
        let panel = CloudPricingSheetPanel(page: page, size: CGSize(width: Self.sheetWidth, height: Self.initialHeight))
        panel.onCancel = { [weak self] in self?.dismiss() }
        self.panel = panel
        self.page = page
        parent = window
        // AppKit never ends a sheet whose window closes: end it here.
        parentClose = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        window.beginSheet(panel)
        panel.makeKey()
        page.focusPage()
        return true
    }

    private func resize(to contentHeight: CGFloat) {
        guard let panel else { return }
        let clamped = min(max(ceil(contentHeight), 320), 640)
        guard abs(panel.contentLayoutRect.height - clamped) >= 1 else { return }
        panel.setContentSize(CGSize(width: Self.sheetWidth, height: clamped))
    }

    /// Closes the sheet and releases its webview.
    public func dismiss() {
        if let parentClose { NotificationCenter.default.removeObserver(parentClose) }
        parentClose = nil
        parent = nil
        let closingPage = page
        page = nil
        let closingPanel = panel
        panel = nil
        if let closingPanel {
            if let sheetParent = closingPanel.sheetParent {
                sheetParent.endSheet(closingPanel)
            } else {
                closingPanel.orderOut(nil)
            }
        }
        closingPage?.close()
    }
}

/// Borderless glass sheet panel framing the React Studio Cards page.
final class CloudPricingSheetPanel: NSPanel {
    var onCancel: (() -> Void)?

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
        isReleasedWhenClosed = false

        let glass = Glass.makeSurface(.sheet, cornerRadius: CloudPricingSheet.cornerRadius)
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

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}
