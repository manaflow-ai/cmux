import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The quiet row under an open group with no members (`SidebarRowKey.emptyGroup`, user 9757): dimmed
/// "No workspaces · drag one here" where a member's title would start. A drop over it goes into the
/// group; a hover offers New Workspace and a click makes one in the group (the header's + path).
/// A + on the trailing column shows at rest (user 17912, "empty workspace needs plus button"), so the
/// way to fill the group reads without a hover. One label and one button, no observers: the text
/// changes only when the hover or the offer does.
final class EmptyGroupRowView: SidebarRowView {
    private struct Content: Hashable {
        let groupID: String
        let groupName: String
        let font: NSFont
    }

    private struct TextState: Equatable {
        let groupName: String
        let hasAdd: Bool
        let offersAdd: Bool
    }

    struct LayoutKey: Equatable {
        let bounds: NSRect
        let scale: CGFloat
        let textX: CGFloat
        let addHidden: Bool
        let trailingSlotSide: CGFloat
        let font: NSFont?
        let text: String
    }

    private let label = SidebarRowView.label(font: SidebarStyle.subtitleFont)
    /// The +: New Workspace in Group, as a click on the row and the header's + run.
    let addButton = SidebarIconButton(plus: Strings.newWorkspace)
    /// A click makes a workspace in the group (`SidebarListView.wire` sets it with the action).
    var onAdd: (() -> Void)? { didSet { if (onAdd == nil) != (oldValue == nil) { updateText() } } }
    private var groupName = ""
    private var appliedTextState: TextState?
    private(set) var appliedLayoutKey: LayoutKey?

    override var interactiveSubviews: [NSView] { [addButton] }

    required init(key: SidebarRowKey) {
        super.init(key: key)
        label.alignment = .natural
        addSubview(label)
        addSubview(addButton)
        addButton.onPress = { [weak self] in self?.onAdd?() }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    func configure(groupID: GroupID, groupName: String) {
        let font = SidebarStyle.subtitleFont
        guard needsConfigure(Content(groupID: groupID.rawValue, groupName: groupName, font: font)) else { return }
        self.groupName = groupName
        addButton.setAccessibilityIdentifier("cmux.sidebar.group.\(groupID.rawValue).emptyAdd")
        label.setFont(font)
        appliedLayoutKey = nil
        updateText(force: true)
    }

    /// Whether the hover shows the add offer now.
    private var offersAdd: Bool { isHovered && onAdd != nil }

    private func updateText(force: Bool = false) {
        let hasAdd = onAdd != nil
        let state = TextState(groupName: groupName, hasAdd: hasAdd, offersAdd: offersAdd)
        guard force || appliedTextState != state else { return }
        appliedTextState = state
        label.setString(state.offersAdd ? Strings.newWorkspace : Strings.groupEmpty)
        setAccessibilityLabel("\(groupName), \(Strings.groupEmpty)")
        setAccessibilityHelp(hasAdd ? Strings.newWorkspace : nil)
        if addButton.isHidden != !hasAdd { addButton.isHidden = !hasAdd }
        appliedLayoutKey = nil
        needsLayout = true
        needsDisplay = true
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onAdd else { return false }
        onAdd()
        return true
    }

    override func hoverChanged() {
        guard onAdd != nil else { return }
        super.hoverChanged()
        updateText()
    }

    override func prepareForReuse(key: SidebarRowKey) {
        super.prepareForReuse(key: key)
        onAdd = nil
        appliedTextState = nil
        appliedLayoutKey = nil
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        let x = SidebarStyle.columns(rowWidth: b.width).text(hasLeadingMark: false) - SidebarStyle.labelCellPadding
        let side = SidebarStyle.trailingSlotSide
        let addHidden = addButton.isHidden
        let key = LayoutKey(
            bounds: b,
            scale: window?.backingScaleFactor ?? 2,
            textX: x,
            addHidden: addHidden,
            trailingSlotSide: side,
            font: label.font,
            text: label.stringValue
        )
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        let h = ceil(label.intrinsicContentSize.height)
        // The + centers on the trailing column, where the header's chevron above it sits; the label ends left of it.
        let buttonFrame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.height / 2, side: side)
        if addButton.frame != buttonFrame { addButton.frame = buttonFrame }
        let end = addHidden ? b.width - Metrics.space2 : buttonFrame.minX - Metrics.space2
        let labelFrame = NSRect(x: x, y: SidebarStyle.textY(label, centerY: b.midY), width: max(0, end - x), height: h)
        if label.frame != labelFrame { label.frame = labelFrame }
    }

    override func updateLayer() {
        performWithTheme {
            label.setColor(offersAdd ? Palette.textSecondary : Palette.textTertiary)
            paintFill(offersAdd ? Palette.hoverFill : nil)
        }
    }
}
