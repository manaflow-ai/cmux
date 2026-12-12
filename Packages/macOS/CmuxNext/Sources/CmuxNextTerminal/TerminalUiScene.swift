#if DEBUG
public import AppKit
public import CmuxNextDesign

/// DEBUG ONLY: the UI shell's Terminal scene (Prototypes/UiLayerHost `cmux-ui-terminal --shoot DIR --scene
/// terminal-chrome`). It exercises `TerminalHostView`'s real placement, background and overlay chrome around a fixed
/// grid fixture, so Terminal changes get deterministic light and dark before/after shots without a live daemon or PTY.
@MainActor
public struct TerminalUiScene {
    public init() {}
    public static func show() -> [AnyObject] {
        let contentRect = NSRect(x: 0, y: 0, width: 980, height: 620)
        let window = NSWindow(contentRect: contentRect, styleMask: [.titled], backing: .buffered, defer: false)
        let view = TerminalPreviewView(frame: contentRect)
        view.autoresizingMask = [.width, .height]
        window.title = "Terminal: Chrome"
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        return [window, view]
    }
}

@MainActor
private final class TerminalPreviewView: NSView {
    private let host: TerminalHostView

    override init(frame: NSRect) {
        host = TerminalHostView(initialFrame: frame)
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor  // glass-opaque-allow: DEBUG fixture window background for deterministic scene shots

        host.autoresizingMask = [.width, .height]
        addSubview(host)

        let toolbar = TerminalPreviewToolbar()
        let grid = TerminalFixtureGridView(frame: frame)
        grid.topInset = toolbar.intrinsicContentSize.height + 2 * Metrics.panelInset
        host.installPreviewSurface(grid)
        host.topOverlay = toolbar
        host.bottomAccessory = TerminalPreviewFooter()
        host.showStatus(.connected)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        host.frame = bounds
    }
}

#endif
