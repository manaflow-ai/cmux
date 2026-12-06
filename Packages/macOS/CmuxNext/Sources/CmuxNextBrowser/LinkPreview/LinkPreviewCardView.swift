import AppKit
import CmuxNextDesign

/// The Shift-hover link preview card (CMUX-2260): the link's address on top, the page under it once
/// it reads (``LinkPreviewPage``). Glass, on the page's overlay host like the link status bubble, so
/// it shows over a Chromium page. It never takes a click: the page under it keeps its hover.
final class LinkPreviewCardView: NSView {
    static let size = CGSize(width: 440, height: 300)
    static let headerHeight: CGFloat = 26
    static var pageHeight: CGFloat { size.height - headerHeight }

    private let address = NSTextField(labelWithString: "")
    private let pageSlot = NSView()
    /// The page shown under the address, if any.
    private weak var shownPage: NSView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        address.translatesAutoresizingMaskIntoConstraints = false
        address.lineBreakMode = .byTruncatingMiddle
        address.maximumNumberOfLines = 1
        address.font = BrowserMetrics.captionFont
        pageSlot.translatesAutoresizingMaskIntoConstraints = false
        pageSlot.wantsLayer = true
        pageSlot.layer?.cornerRadius = BrowserMetrics.overlayCornerRadius / 2
        pageSlot.layer?.masksToBounds = true
        let content = OverlayBackingView()
        content.addSubview(address)
        content.addSubview(pageSlot)
        let glass = Glass.makeSurface(.popover, content: content, cornerRadius: BrowserMetrics.overlayCornerRadius)
        addSubview(glass)
        let inset: CGFloat = 6
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.size.width),
            heightAnchor.constraint(equalToConstant: Self.size.height),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor), glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor), glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            address.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: BrowserMetrics.overlayPadding),
            content.trailingAnchor.constraint(equalTo: address.trailingAnchor, constant: BrowserMetrics.overlayPadding),
            address.centerYAnchor.constraint(equalTo: content.topAnchor, constant: Self.headerHeight / 2),
            pageSlot.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            content.trailingAnchor.constraint(equalTo: pageSlot.trailingAnchor, constant: inset),
            pageSlot.topAnchor.constraint(equalTo: content.topAnchor, constant: Self.headerHeight),
            content.bottomAnchor.constraint(equalTo: pageSlot.bottomAnchor, constant: inset),
        ])
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The address shown (tests, diagnostics).
    var text: String { address.stringValue }

    /// Whether the page shows under the address (tests, diagnostics).
    var showsPage: Bool { shownPage != nil }

    /// Shows `url`'s address, and `page` under it (nil: the outline, no page yet).
    func show(_ url: URL, page: NSView?) {
        let line = (url.host() ?? "") + (url.path() == "/" ? "" : url.path())
        if address.stringValue != line { address.stringValue = line }
        guard page !== shownPage else { return }
        shownPage?.removeFromSuperview()
        shownPage = page
        guard let page else { return }
        page.translatesAutoresizingMaskIntoConstraints = false
        pageSlot.addSubview(page)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: pageSlot.leadingAnchor), page.trailingAnchor.constraint(equalTo: pageSlot.trailingAnchor),
            page.topAnchor.constraint(equalTo: pageSlot.topAnchor), page.bottomAnchor.constraint(equalTo: pageSlot.bottomAnchor),
        ])
    }

    /// The card never takes the mouse.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        performWithTheme { address.textColor = Palette.textSecondary }
    }
}
