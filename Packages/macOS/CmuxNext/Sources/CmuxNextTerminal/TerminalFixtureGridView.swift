#if DEBUG
import AppKit
import CmuxNextDesign

@MainActor
final class TerminalFixtureGridView: NSView {
    private let topInset: CGFloat
    private let rows = [
        "~/Projects/cmux  ·  feat-cmux-next",
        "$ git status --short",
        " M Packages/macOS/CmuxNext/Sources/CmuxNextTerminal",
        "$ swift test CmuxNextTerminal",
        "  Test Suite 'Terminal' passed",
        "  14 tests, 0 failures",
        "$ ",
    ]

    init(topInset: CGFloat) {
        self.topInset = topInset
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let background = NSColor.textBackgroundColor  // glass-opaque-allow: DEBUG terminal grid fixture needs an opaque text surface for deterministic cell contrast
        let foreground = NSColor.textColor
        background.setFill()
        bounds.fill()

        let cellHeight: CGFloat = 19
        let inset = CGPoint(x: 22, y: bounds.height - topInset - cellHeight)
        let font = Typography.system(.monospaced, size: TypeScale.detail, weight: TypeScale.regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: foreground]
        for (row, text) in rows.enumerated() {
            let y = inset.y - CGFloat(row) * cellHeight
            NSString(string: text).draw(at: CGPoint(x: inset.x, y: y), withAttributes: attributes)
        }

        let promptWidth = NSString(string: rows[rows.count - 1]).size(withAttributes: attributes).width
        let cursor = NSRect(x: inset.x + promptWidth, y: inset.y - CGFloat(rows.count - 1) * cellHeight,
                            width: 2, height: 16)
        NSColor.systemGreen.setFill()
        cursor.fill()
    }
}
#endif
