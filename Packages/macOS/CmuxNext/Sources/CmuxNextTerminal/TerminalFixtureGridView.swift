#if DEBUG
import AppKit
import CmuxNextDesign

@MainActor
final class TerminalFixtureGridView: NSView {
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
        let background = NSColor.textBackgroundColor  // glass-opaque-allow: DEBUG terminal grid fixture needs an opaque text surface for deterministic cell contrast
        let foreground = NSColor.textColor
        background.setFill()
        bounds.fill()

        let cellWidth: CGFloat = 8
        let cellHeight: CGFloat = 19
        let inset = CGPoint(x: 22, y: bounds.height - 30)
        let font = Typography.system(.monospaced, size: TypeScale.detail, weight: TypeScale.regular)
        for (row, text) in rows.enumerated() {
            let y = inset.y - CGFloat(row) * cellHeight
            NSString(string: text).draw(at: CGPoint(x: inset.x, y: y), withAttributes: [
                .font: font,
                .foregroundColor: foreground,
            ])
        }

        let cursor = NSRect(x: inset.x + CGFloat(rows.last?.count ?? 0) * cellWidth + 2,
                            y: inset.y - 2, width: 2, height: 16)
        NSColor.systemGreen.setFill()
        cursor.fill()
    }
}
#endif
