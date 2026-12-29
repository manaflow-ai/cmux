import AppKit
import CmuxNextDesign

/// Group by Folder's header: the folder's name in the group header's quiet
/// style, the full path as its tooltip. A label only: no menu of its own,
/// no collapse, no drop target.
final class FolderHeaderRowView: SidebarRowView {
    private struct Content: Hashable {
        let folder: String
        let fontSize: CGFloat
    }

    struct LayoutKey: Equatable {
        let bounds: NSRect
        let lead: CGFloat
        let fontSize: CGFloat
        let text: String
    }

    private let name = SidebarRowView.label(font: SidebarStyle.headerFont)
    private(set) var appliedLayoutKey: LayoutKey?

    required init(key: SidebarRowKey) {
        super.init(key: key)
        addSubview(name)
    }

    func configure(folder: String) {
        guard needsConfigure(Content(folder: folder, fontSize: SidebarStyle.headerFont.pointSize)) else { return }
        name.setString(SidebarFolderTitle.title(folder))
        name.setFont(SidebarStyle.headerFont)
        // A header row shows its name: no tooltip (a1315's cuts 2 and 3); VoiceOver hears the whole folder.
        setAccessibilityHelp(folder.isEmpty ? nil : folder)
        setAccessibilityLabel(name.stringValue)
        appliedLayoutKey = nil
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        let x = SidebarStyle.columns(rowWidth: b.width).lead - SidebarStyle.labelCellPadding
        let key = LayoutKey(bounds: b, lead: x, fontSize: name.font?.pointSize ?? 0, text: name.stringValue)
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
