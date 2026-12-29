import AppKit
import CmuxNextDesign

/// Group by Folder's header: the folder's name in the group header's quiet
/// style, the full path as its tooltip. A label only: no menu of its own,
/// no collapse, no drop target.
final class FolderHeaderRowView: SidebarRowView {
    private struct Content: Hashable {
        let folder: String
        let font: NSFont
    }

    struct LayoutKey: Equatable {
        let bounds: NSRect
        let lead: CGFloat
        let scale: CGFloat
        let font: NSFont?
        let text: String
    }

    private let name = SidebarRowView.label(font: SidebarStyle.headerFont)
    private(set) var appliedLayoutKey: LayoutKey?

    required init(key: SidebarRowKey) {
        super.init(key: key)
        addSubview(name)
    }

    func configure(folder: String) {
        let font = SidebarStyle.headerFont
        guard needsConfigure(Content(folder: folder, font: font)) else { return }
        name.setString(SidebarFolderTitle.title(folder))
        name.setFont(font)
        // A header row shows its name: no tooltip (a1315's cuts 2 and 3); VoiceOver hears the whole folder.
        setAccessibilityHelp(folder.isEmpty ? nil : folder)
        setAccessibilityLabel(name.stringValue)
        appliedLayoutKey = nil
        needsLayout = true
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        let x = SidebarStyle.columns(rowWidth: b.width).lead - SidebarStyle.labelCellPadding
        let scale = window?.backingScaleFactor ?? 2
        let key = LayoutKey(bounds: b, lead: x, scale: scale, font: name.font, text: name.stringValue)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        let h = ceil(name.intrinsicContentSize.height)
        let frame = NSRect(x: x, y: SidebarStyle.textY(name, centerY: b.midY), width: max(0, b.width - x - Metrics.space2), height: h)
        if name.frame != frame { name.frame = frame }
    }

    override func updateLayer() {
        performWithTheme { name.setColor(Palette.textSecondary) }
    }
}
