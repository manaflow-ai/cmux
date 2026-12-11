#if DEBUG
public import AppKit

/// DEBUG ONLY: the UI shell's Terminal scene (Prototypes/UiLayerHost `cmux-ui-terminal --shoot DIR --scene
/// terminal-chrome`). It exercises `TerminalHostView`'s real placement, background and overlay chrome around a fixed
/// grid fixture, so Terminal changes get deterministic light and dark before/after shots without a live daemon or PTY.
@MainActor
public enum TerminalUiScene {
    public static func show() -> [AnyObject] {
        let view = TerminalPreviewView(frame: NSRect(x: 0, y: 0, width: 980, height: 620))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered,
                              defer: false)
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

    init(frame: NSRect) {
        host = TerminalHostView(initialFrame: frame)
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        host.autoresizingMask = [.width, .height]
        addSubview(host)

        let grid = TerminalFixtureGridView(frame: .zero)
        host.installPreviewSurface(grid)
        host.topOverlay = TerminalPreviewToolbar()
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

@MainActor
private final class TerminalFixtureGridView: NSView {
    private let rows = [
        "~/Projects/cmux  ·  feat-cmux-next",
        "$ git status --short",
        " M Packages/macOS/CmuxNext/Sources/CmuxNextTerminal",
        "$ swift test CmuxNextTerminal",
        "  Test Suite 'Terminal' passed",
        "  14 tests, 0 failures",
        "$ _",
    ]

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let background = dark ? NSColor(calibratedRed: 0.075, green: 0.085, blue: 0.105, alpha: 1) :
            NSColor(calibratedRed: 0.965, green: 0.965, blue: 0.955, alpha: 1)
        let foreground = dark ? NSColor(calibratedWhite: 0.92, alpha: 1) : NSColor(calibratedWhite: 0.16, alpha: 1)
        background.setFill()
        bounds.fill()

        let cellWidth: CGFloat = 8
        let cellHeight: CGFloat = 19
        let inset = CGPoint(x: 22, y: bounds.height - 30)
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        for (row, text) in rows.enumerated() {
            let y = inset.y - CGFloat(row) * cellHeight
            NSString(string: text).draw(at: CGPoint(x: inset.x, y: y), withAttributes: [
                .font: font,
                .foregroundColor: foreground,
            ])
        }

        let cursor = NSRect(x: inset.x + CGFloat(rows.last?.count ?? 0) * cellWidth + 2,
                            y: inset.y - 2, width: 2, height: 16)
        (dark ? NSColor.systemGreen : NSColor.systemBlue).setFill()
        cursor.fill()
    }
}

@MainActor
private final class TerminalPreviewToolbar: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 420, height: 34) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor(calibratedWhite: 0.16, alpha: 0.96) : NSColor(calibratedWhite: 0.93, alpha: 0.96)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
        NSString(string: "demo  ·  zsh  ·  120 × 36").draw(at: CGPoint(x: 14, y: 9), withAttributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
            .foregroundColor: dark ? NSColor.white : NSColor.black,
        ])
    }
}

@MainActor
private final class TerminalPreviewFooter: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 420, height: 28) }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor(calibratedWhite: 0.12, alpha: 0.96) : NSColor(calibratedWhite: 0.90, alpha: 0.96)).setFill()
        bounds.fill()
        NSString(string: "Connected   UTF-8   LF   120 × 36").draw(at: CGPoint(x: 16, y: 7), withAttributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: dark ? NSColor(calibratedWhite: 0.85, alpha: 1) : NSColor(calibratedWhite: 0.25, alpha: 1),
        ])
    }
}
#endif
