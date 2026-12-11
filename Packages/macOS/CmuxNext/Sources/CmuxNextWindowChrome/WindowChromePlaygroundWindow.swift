#if CMUX_UI_LAYER_PREVIEW
import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens

/// A fixed, real titlebar surface for the UI shell gallery.
///
/// `CmuxNextApp` owns the live `WindowRootView` wiring. This preview keeps the same public
/// titlebar controls and spacing in a small domain module so the gallery can draw the chrome
/// without linking the app composition root.
@MainActor
public final class WindowChromePlaygroundWindow {
    private var window: NSWindow?

    public init() {}

    public func show(collapsed: Bool = false) {
        let window = window ?? makeWindow()
        self.window = window
        window.contentView = WindowChromePlaygroundView(collapsed: collapsed)
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1_100, height: 720),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "cmux"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 760, height: 480)
        window.setAccessibilityIdentifier("cmux.windowChromePlayground")
        window.center()
        return window
    }
}

@MainActor
private final class WindowChromePlaygroundView: NSView {
    private let collapsed: Bool
    private let sidebarWidth: CGFloat = 248
    private let titlebarHeight: CGFloat = 68

    override var isFlipped: Bool { true }

    init(collapsed: Bool) {
        self.collapsed = collapsed
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityIdentifier("cmux.windowChromePlayground.\(collapsed ? "collapsed" : "expanded")")
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func build() {
        let toggle = TitlebarBandButton(symbol: collapsed ? "sidebar.left" : "rectangle.lefthalf.inset.filled.arrow.left")
        let back = TitlebarBandButton(symbol: "chevron.left")
        let forward = TitlebarBandButton(symbol: "chevron.right")
        TitlebarBandButton.styleTopRow(toggle: toggle, back: back, forward: forward)
        toggle.setAccessibilityIdentifier("cmux.windowChrome.toggleSidebar")
        back.setAccessibilityIdentifier("cmux.windowChrome.back")
        forward.setAccessibilityIdentifier("cmux.windowChrome.forward")
        [toggle, back, forward].forEach(addSubview)

        let title = ThemedLabel(labelWithString: collapsed ? "Workspace · sidebar hidden" : "Workspace")
        title.font = Typography.bodyEmphasized
        title.themeColor = { Palette.textPrimary }
        title.frame = NSRect(x: 144, y: 23, width: 360, height: 22)
        title.autoresizingMask = [.maxXMargin]
        addSubview(title)

        let status = ThemedLabel(labelWithString: "feat-cmux-next  ·  This Mac")
        status.font = Typography.caption
        status.themeColor = { Palette.textSecondary }
        status.alignment = .right
        status.frame = NSRect(x: 670, y: 25, width: 380, height: 18)
        status.autoresizingMask = [.minXMargin]
        addSubview(status)

        let sidebar = SidebarChromePreviewView(hidden: collapsed)
        sidebar.frame = NSRect(x: 0, y: titlebarHeight, width: collapsed ? 56 : sidebarWidth,
                               height: max(0, bounds.height - titlebarHeight))
        sidebar.autoresizingMask = [.height, .maxXMargin]
        addSubview(sidebar, positioned: .below, relativeTo: title)

        let content = ChromeContentPreviewView()
        content.frame = NSRect(x: collapsed ? 56 : sidebarWidth, y: titlebarHeight,
                               width: max(0, bounds.width - (collapsed ? 56 : sidebarWidth)),
                               height: max(0, bounds.height - titlebarHeight))
        content.autoresizingMask = [.width, .height, .minXMargin]
        addSubview(content, positioned: .below, relativeTo: title)
        layoutTopRow(toggle: toggle, back: back, forward: forward)
    }

    private func layoutTopRow(toggle: NSView, back: NSView, forward: NSView) {
        let side = TopRowSpacing.buttonSide
        let gap = TopRowSpacing.glyphGap
        toggle.frame = NSRect(x: 66, y: 16, width: side, height: side)
        back.frame = NSRect(x: toggle.frame.maxX + gap, y: 16, width: side, height: side)
        forward.frame = NSRect(x: back.frame.maxX + gap, y: 16, width: side, height: side)
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.windowBackground.setFill()
        dirtyRect.fill()
        Palette.textTertiary.withAlphaComponent(0.2).setFill()
        NSRect(x: 0, y: titlebarHeight - 1, width: bounds.width, height: 1).fill()
    }
}

@MainActor
private final class SidebarChromePreviewView: NSView {
    private let isCollapsed: Bool
    private var labels: [ThemedLabel] = []

    override var isFlipped: Bool { true }

    init(hidden: Bool) {
        self.isCollapsed = hidden
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityIdentifier("cmux.windowChrome.sidebar")
        if !isCollapsed {
            let names = [
                "Home",
                "Pinned workspace",
                "This Mac",
                "Selected workspace",
                "Agent working",
                "Unread reply",
            ]
            labels = names.enumerated().map { index, label in
                let text = ThemedLabel(labelWithString: label)
                text.font = index == 3 ? Typography.bodyEmphasized : Typography.body
                text.themeColor = { index == 3 ? Palette.textPrimary : Palette.textSecondary }
                addSubview(text)
                return text
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        for (index, label) in labels.enumerated() {
            let y = 26 + CGFloat(index) * 42
            label.frame = NSRect(x: 18, y: y, width: max(0, bounds.width - 30), height: 20)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.sidebarBackground.setFill()
        dirtyRect.fill()
        guard !isCollapsed else {
            Palette.textTertiary.withAlphaComponent(0.2).setFill()
            NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
            return
        }
        Palette.textTertiary.withAlphaComponent(0.2).setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }
}

@MainActor
private final class ChromeContentPreviewView: NSView {
    private let heading: ThemedLabel
    private let detail: ThemedLabel

    override var isFlipped: Bool { true }

    init() {
        heading = ThemedLabel(labelWithString: "Window chrome")
        detail = ThemedLabel(labelWithString: "Titlebar, traffic-light reserve, toolbar band, and pane surface")
        super.init(frame: .zero)
        heading.font = Typography.title
        heading.themeColor = { Palette.textPrimary }
        detail.font = Typography.body
        detail.themeColor = { Palette.textSecondary }
        addSubview(heading)
        addSubview(detail)
        setAccessibilityIdentifier("cmux.windowChrome.content")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        let card = cardRect
        heading.frame = NSRect(x: card.minX + 28, y: card.minY + 28, width: 360, height: 28)
        detail.frame = NSRect(x: card.minX + 28, y: card.minY + 68, width: min(620, max(0, card.width - 56)), height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.contentBackground.setFill()
        dirtyRect.fill()
        let card = cardRect
        Palette.elevatedBackground.setFill()
        NSBezierPath(roundedRect: card, xRadius: 12, yRadius: 12).fill()
    }

    private var cardRect: NSRect {
        NSRect(x: 32, y: 34, width: max(0, bounds.width - 64), height: max(0, bounds.height - 68))
    }
}
#endif
