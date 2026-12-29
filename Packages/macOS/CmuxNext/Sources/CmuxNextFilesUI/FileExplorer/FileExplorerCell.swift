package import AppKit
import CmuxNextDesign

/// One file explorer row: a disclosure arrow for folders, the item's icon and
/// name, indented by its depth, and its git state's letter at the end. The
/// name becomes editable for Rename.
package final class FileExplorerCell: NSTableCellView {
    private struct RowKey: Equatable {
        let name: String
        let depth: Int
        let isFolder: Bool
        let isExpanded: Bool
        let git: FileGitState?
        let space2: CGFloat
    }

    private let arrow = NSImageView()
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private var indent: NSLayoutConstraint?
    private var appliedRowKey: RowKey?
    package var showApplyCount = 0

    package init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        name.font = Typography.body
        name.lineBreakMode = .byTruncatingMiddle
        // Rename makes the name editable; its caret shows focus, not a ring.
        name.focusRingType = .none
        badge.font = Typography.caption
        badge.alignment = .right
        for view in [arrow, icon, name, badge] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        arrow.contentTintColor = .secondaryLabelColor
        let indent = arrow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space2)
        self.indent = indent
        NSLayoutConstraint.activate([
            indent,
            arrow.centerYAnchor.constraint(equalTo: centerYAnchor),
            arrow.widthAnchor.constraint(equalToConstant: 10),
            icon.leadingAnchor.constraint(equalTo: arrow.trailingAnchor, constant: Metrics.space1),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: Metrics.space1),
            name.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -Metrics.space1),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space3),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 14),
        ])
        textField = name
        imageView = icon
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Runs after each layout pass of this cell (the list's work meter counts it).
    package var onLayout: (@MainActor () -> Void)?

    package override func layout() {
        super.layout()
        onLayout?()
    }

    private static let chevronDownImage = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)
    private static let chevronRightImage = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
    private static let folderImage = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
    private static let docImage = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)

    package func show(_ row: FileExplorerRow) {
        let wasEditing = name.isEditable || name.isSelectable || name.delegate != nil
        if wasEditing { endEditing() }
        let space2 = Metrics.space2
        let key = RowKey(
            name: row.name,
            depth: row.depth,
            isFolder: row.isFolder,
            isExpanded: row.isExpanded,
            git: row.git,
            space2: space2
        )
        guard appliedRowKey != key || name.stringValue != row.name else { return }
        appliedRowKey = key
        showApplyCount += 1

        let nextIndent = space2 + CGFloat(row.depth) * 14
        if indent?.constant != nextIndent { indent?.constant = nextIndent }
        let nextArrow = row.isFolder ? (row.isExpanded ? Self.chevronDownImage : Self.chevronRightImage) : nil
        if arrow.image !== nextArrow { arrow.image = nextArrow }
        let nextIcon = row.isFolder ? Self.folderImage : Self.docImage
        if icon.image !== nextIcon { icon.image = nextIcon }
        if name.stringValue != row.name { name.stringValue = row.name }
        let nextBadge = row.git?.badge ?? ""
        if badge.stringValue != nextBadge { badge.stringValue = nextBadge }
        let nextColor = row.git.map(Self.color) ?? .secondaryLabelColor
        if badge.textColor != nextColor { badge.textColor = nextColor }
        setAccessibilityLabel(row.git.map { "\(row.name), \(FileExplorerStrings.gitState($0))" } ?? row.name)
    }

    /// Makes the name editable (Rename); `delegate` gets the end of editing.
    package func beginEditing(delegate: any NSTextFieldDelegate) {
        name.isEditable = true
        name.isSelectable = true // text-focus-allow: the rename field in a sidebar row; the ring shows where typing goes (accessibility).
        name.delegate = delegate
        window?.makeFirstResponder(name)
        name.currentEditor()?.selectedRange = NSRange(location: 0, length: ((name.stringValue as NSString).deletingPathExtension as NSString).length)
    }

    /// The name is a label again.
    package func endEditing() {
        name.isEditable = false
        name.isSelectable = false
        name.delegate = nil
    }

    private static func color(_ state: FileGitState) -> NSColor {
        switch state {
        case .modified, .renamed, .containsChanges: .systemOrange
        case .added, .untracked: .systemGreen
        case .deleted, .conflicted: .systemRed
        }
    }
}
