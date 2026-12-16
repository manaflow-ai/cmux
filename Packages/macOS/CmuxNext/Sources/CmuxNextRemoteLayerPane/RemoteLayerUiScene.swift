#if DEBUG
public import AppKit
import CmuxNextDesign
import CmuxTheme

/// DEBUG ONLY: the UI shell's any-content pane scene (Prototypes/UiLayerHost `cmux-ui-agentpane --shoot DIR --scene
/// remote-layer-states`): every state a pane shows, from the module's own views, on captioned boards, without the app
/// or a helper. The approval card is a child window of glass the shell's snapshot does not draw; the real app's
/// captures show it.
@MainActor
public struct RemoteLayerUiScene {
    public init() {}
    /// Opens the scene `name`'s windows and returns what the caller keeps alive for the shot.
    public static func show(_ name: String) -> [AnyObject] {
        switch name {
        case "remote-layer-states": states()
        default: []
        }
    }

    static let local = RemoteLayerHelperSigner(identifier: "viewer", teamID: nil, cdhash: String(repeating: "a1", count: 20),
                                               path: "/Users/you/Projects/viewer/.build/debug/viewer")

    /// Every pane state, each captioned on the board: the states at the size of a pane in a split, then the new
    /// states in narrow panes (a three-way split) and in a wide one (a pane alone in a large window).
    private static func states() -> [AnyObject] {
        let split = NSSize(width: 520, height: 340), narrow = NSSize(width: 300, height: 280), wide = NSSize(width: 1100, height: 640)
        let notAdded = RemoteLayerPaneSession.Phase.blocked(.notAdded(local))
        let notSigned = RemoteLayerPaneSession.Phase.blocked(.notSigned("/Users/you/bin/viewer.sh is a script"))
        return [
            board("Every pane state (a pane in a split)", columns: 3, [
                ("Empty: no helper yet", pane(.empty, size: split)),
                ("Restored: waits for the person", pane(.paused, size: split)),
                ("Starting", pane(.starting, size: split)),
                ("Running", pane(.running, size: split)),
                ("Not responding", pane(.notResponding, size: split)),
                ("Crashed", pane(.ended(reason: "killed by signal 11 (SIGSEGV)", crashed: true), size: split)),
                ("Quit", pane(.ended(reason: "exited 0", crashed: false), size: split)),
                ("NEW Not added: Add asks on the card", pane(notAdded, size: split)),
                ("NEW Not signed: nothing to add", pane(notSigned, size: split)),
                ("NEW A new build in Preview", pane(.running, preview: true, size: split)),
                ("A helper's error", pane(.running, error: "viewer: could not open data.json", size: split)),
            ]),
            board("The new states in narrow panes", columns: 3, [
                ("Not added", pane(notAdded, size: narrow)),
                ("Not signed", pane(notSigned, size: narrow)),
                ("Preview", pane(.running, preview: true, size: narrow)),
            ]),
            board("The new states in a wide pane", columns: 1, [
                ("Not added", pane(notAdded, size: wide)),
                ("Preview", pane(.running, preview: true, size: wide)),
            ]),
        ]
    }

    private static func pane(_ phase: RemoteLayerPaneSession.Phase, preview: Bool = false, error: String? = nil, size: NSSize) -> NSView {
        let pane = RemoteLayerPaneView(frame: NSRect(origin: .zero, size: size))
        // A stand-in for the helper's picture where one would show.
        switch phase {
        case .running, .notResponding: pane.addSubview(StandInPicture(frame: pane.bounds), positioned: .below, relativeTo: nil)
        default: break
        }
        pane.showPhase(phase, name: "viewer")
        pane.showPreview(preview)
        if let error { pane.showError(error) }
        return pane
    }

    /// One borderless window (the screen never squeezes it) of `items`, each under its caption, `columns` to a row.
    private static func board(_ title: String, columns: Int, _ items: [(String, NSView)]) -> NSWindow {
        let pad: CGFloat = 20, gap: CGFloat = 18, captionHeight: CGFloat = 22
        let rows = stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
        let cellWidth = items.map(\.1.frame.width).max() ?? 0
        let rowHeights = rows.map { row in (row.map(\.1.frame.height).max() ?? 0) + captionHeight }
        let width = pad * 2 + CGFloat(min(columns, items.count)) * cellWidth + CGFloat(min(columns, items.count) - 1) * gap
        let height = pad * 2 + captionHeight * 1.5 + rowHeights.reduce(0, +) + CGFloat(rows.count) * gap
        let content = FlippedBoard(frame: NSRect(x: 0, y: 0, width: width, height: height))
        content.addSubview(label(title, emphasis: true, frame: NSRect(x: pad, y: pad, width: width - pad * 2, height: captionHeight)))
        var y = pad + captionHeight * 1.5 + gap / 2
        for (row, rowHeight) in zip(rows, rowHeights) {
            for (column, item) in row.enumerated() {
                let x = pad + CGFloat(column) * (cellWidth + gap)
                content.addSubview(label(item.0, emphasis: false, frame: NSRect(x: x, y: y, width: cellWidth, height: captionHeight)))
                item.1.setFrameOrigin(NSPoint(x: x, y: y + captionHeight))
                content.addSubview(item.1)
                content.scope.root(item.1)
            }
            y += rowHeight + gap
        }
        let window = NSWindow(contentRect: content.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = content
        content.followAppearance()
        window.orderFrontRegardless()
        content.layoutSubtreeIfNeeded()
        return window
    }

    private static func label(_ text: String, emphasis: Bool, frame: NSRect) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = Typography.system(size: emphasis ? TypeScale.title : TypeScale.detail, weight: emphasis ? TypeScale.emphasis : .regular)
        label.textColor = emphasis ? .labelColor : .secondaryLabelColor
        label.frame = frame
        return label
    }
}

/// A board laid out from the top. What it shows draws in a light theme on a light board and a dark one on a dark board,
/// as cmux's views do when the person's theme is light or dark (the shell's own theme stays dark).
private final class FlippedBoard: NSView {
    override var isFlipped: Bool { true }
    let scope = ThemeScope(level: .room)
    private static let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x1D1D1F))
    private static let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xE6E6E6))

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        followAppearance()
    }

    func followAppearance() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        scope.setOverride(ThemeSpec(dark ? "Scene Dark" : "Scene Light"), input: dark ? Self.dark : Self.light, animated: false)
    }
}

/// Where a helper's picture would be: soft stripes, so states over a picture read as over one.
private final class StandInPicture: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill() // colour-allow: a helper's own pixels, not cmux's
        bounds.fill()
        (dark ? NSColor(white: 0.21, alpha: 1) : NSColor(white: 0.88, alpha: 1)).setFill() // colour-allow: a helper's own pixels, not cmux's
        for row in stride(from: CGFloat(24), to: bounds.height, by: 36) {
            NSRect(x: 24, y: row, width: max(0, bounds.width * 0.6 - 24), height: 14).fill()
        }
    }
}
#endif
