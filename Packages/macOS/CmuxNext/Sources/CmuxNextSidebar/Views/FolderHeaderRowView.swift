import AppKit
import CmuxNextDesign

/// Group by Folder's header: the folder's name in the group header's quiet
/// style, the full path as its tooltip. A label only: no menu of its own,
/// no collapse, no drop target. With `sidebar.folderHeader.badge` it starts
/// with a colored badge of the folder's initials (the t3-code look's projects).
final class FolderHeaderRowView: SidebarRowView {
    private let name = SidebarRowView.label(font: SidebarStyle.headerFont)
    private let badge = NSView()
    private let initials = SidebarRowView.label(font: SidebarStyle.badgeFont)
    private var folder = ""

    required init(key: SidebarRowKey) {
        super.init(key: key)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = Metrics.buttonCornerRadius
        badge.addSubview(initials)
        addSubview(badge)
        addSubview(name)
    }

    /// Up to two letters: the first of the folder name's first two words (split on `-`, `_`, `.`, space), else its
    /// first two characters, upper-cased.
    static func initials(_ folder: String) -> String {
        let title = SidebarFolderTitle.title(folder)
        let words = title.split(whereSeparator: { "-_. ".contains($0) })
        let letters = words.count > 1 ? words.prefix(2).compactMap(\.first).map(String.init).joined() : String(title.prefix(2))
        return letters.uppercased()
    }

    var showsBadge: Bool { DesignSettings.shared.sidebarSections.folderHeaderBadge && !folder.isEmpty }

    func configure(folder: String) {
        self.folder = folder
        name.setString(SidebarFolderTitle.title(folder))
        name.setFont(SidebarStyle.headerFont)
        initials.setString(Self.initials(folder))
        badge.isHidden = !showsBadge
        // A header row shows its name: no tooltip (a1315's cuts 2 and 3); VoiceOver hears the whole folder.
        setAccessibilityHelp(folder.isEmpty ? nil : folder)
        setAccessibilityLabel(name.stringValue)
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        let h = ceil(name.intrinsicContentSize.height)
        var x = SidebarStyle.columns(rowWidth: b.width).lead - SidebarStyle.labelCellPadding
        if showsBadge {
            let side = max(h, 16)
            badge.frame = NSRect(x: x, y: (b.midY - side / 2).rounded(), width: side, height: side)
            let size = initials.intrinsicContentSize
            initials.frame = NSRect(x: ((side - size.width) / 2).rounded(), y: ((side - size.height) / 2).rounded(),
                                    width: ceil(size.width), height: ceil(size.height))
            x += side + Metrics.space2
        }
        name.frame = NSRect(x: x, y: SidebarStyle.textY(name, centerY: b.midY), width: max(0, b.width - x - Metrics.space2), height: h)
        needsDisplay = true
    }

    override func updateLayer() {
        performWithTheme {
            name.setColor(Palette.textSecondary)
            initials.setColor(Palette.onAccent)
            badge.layer?.backgroundColor = GroupColor.unset(id: folder).markColor.cgColor
        }
    }
}
