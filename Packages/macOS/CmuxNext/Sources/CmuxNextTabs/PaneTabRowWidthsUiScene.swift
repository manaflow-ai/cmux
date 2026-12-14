#if DEBUG
public import AppKit
import CmuxNextDesign

/// DEBUG ONLY: the UI shell scene `agentpane-tabrow-widths` (Prototypes/UiLayerHost `cmux-ui-agentpane --shoot DIR
/// --scene agentpane-tabrow-widths`): a pane's tab row beside a chat's tools at three widths, sized as the pane sizes
/// it (``PaneToolbarView/paneWidth(in:sharing:)``), and the narrow one with its + hovered, the ⌄ inside its box (Leo
/// 2026-12-14: "i feel like it's really awkward at narrower widths").
@MainActor
public struct PaneTabRowWidthsUiScene {
    public init() {}
    public static let widths: [CGFloat] = [300, 460, 720]

    /// Opens one window per width, then the narrowest with its + hovered; returns them for the shot.
    public static func show() -> [AnyObject] {
        widths.map { open(width: $0, hoverPlus: false) } + [open(width: widths[0], hoverPlus: true)]
    }

    static let tools = [
        PaneTabRowTool(id: "inspector", symbol: "view.list.short", label: "Session Info"),
        PaneTabRowTool(id: "terminal", symbol: "terminal", label: "Terminal"),
        PaneTabRowTool(id: "browser", symbol: "globe", label: "Browser"),
        PaneTabRowTool(id: "chat-menu", symbol: "ellipsis", label: "Chat menu",
                       menu: [PaneTabRowMenuItem(id: "rename", label: "Rename")]),
    ]

    private static func open(width: CGFloat, hoverPlus: Bool) -> NSWindow {
        let height = TabStripMetrics().stripHeight
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        let titles = ["Kunlun refactor", "Biscuit review", "Cortex notes"]
        let tabs = titles.enumerated().map { TabItem(id: TabID("tab\($0.offset)"), title: $0.element, icon: .symbol("sparkle")) }
        let strip = TabStripView(model: TabStripModel(tabs: tabs, selectedID: TabID("tab1")))
        strip.showsNewTabMenuButton = true
        strip.dragsWindowFromEmptySpace = false
        strip.frame = root.bounds
        root.addSubview(strip)
        strip.layoutSubtreeIfNeeded()
        let toolbar = PaneToolbarView(frame: .zero)
        toolbar.strip = strip
        toolbar.show(nativeItems: tools)
        let bar = toolbar.paneWidth(in: width, sharing: true)
        strip.frame = NSRect(x: 0, y: 0, width: width - bar, height: height)
        toolbar.frame = NSRect(x: width - bar, y: 0, width: bar, height: height)
        root.addSubview(toolbar)
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Tab row: \(Int(width)) pt" + (hoverPlus ? ", + hovered" : "")
        window.isReleasedWhenClosed = false
        window.contentView = root
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        if hoverPlus {
            strip.newTabButton.isHovered = true
            strip.updateChooserReveal()
        }
        root.layoutSubtreeIfNeeded()
        return window
    }
}
#endif
