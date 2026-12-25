import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A list's header (`SidebarRowKey.listHeader`): "Projects" or "Recents", in the sidebar's
/// quiet heading style. Projects also exposes This Mac's Share action, on hover or as the sharing badge while this
/// Mac shares; no menu, fold, or drop target.
final class ListHeaderRowView: SidebarRowView {
    let screenButton = SidebarIconButton(icon: .remoteDisplay, pointSize: { Metrics.smallIconSize - Metrics.space1 }, label: Strings.shareScreen)
    var allowsShare = false { didSet { if allowsShare != oldValue { needsLayout = true } } }
    /// This Mac shares its screen now: the button shows at rest, in the accent (the sharing badge).
    private(set) var sharing = false
    override var interactiveSubviews: [NSView] { [screenButton] }

    private let name = SidebarRowView.label(font: SidebarStyle.headerFont)

    required init(key: SidebarRowKey) {
        super.init(key: key)
        addSubview(name)
        addSubview(screenButton)
        screenButton.isHidden = true
        screenButton.setAccessibilityIdentifier("cmux.sidebar.list.shareScreen")
    }

    func configure(_ header: SidebarListHeader, count: Int, sharesLocalScreen: Bool = false, sharing: Bool = false) {
        allowsShare = sharesLocalScreen && header != .recents
        self.sharing = allowsShare && sharing
        screenButton.tintOverride = self.sharing ? Palette.accent : nil
        screenButton.label = self.sharing ? Strings.sharingScreen : Strings.shareScreen
        let title = switch header {
        case .projects: Strings.projects
        case .recents: Strings.recents
        }
        name.setString(title)
        name.setFont(SidebarStyle.headerFont)
        setAccessibilityElement(true)
        setAccessibilityRole(allowsShare ? .group : .staticText)
        setAccessibilityLabel("\(title), \(Strings.groupCount(count))")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        let h = ceil(name.intrinsicContentSize.height)
        let x = SidebarStyle.columns(rowWidth: b.width).lead - SidebarStyle.labelCellPadding
        // The button keeps its slot (the name never re-truncates) and draws on hover or as the sharing badge only
        // (Leo 2026-11-16: nothing at rest); VoiceOver reaches it through the header's custom action.
        screenButton.isHidden = !(allowsShare && (isHovered || sharing))
        screenButton.frame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.midY, side: SidebarStyle.controlSize, slot: 0)
        let trailing = allowsShare ? screenButton.frame.minX - Metrics.space2 : b.width - Metrics.space2
        name.frame = NSRect(x: x, y: SidebarStyle.textY(name, centerY: b.midY), width: max(0, trailing - x), height: h)
        needsDisplay = true
    }

    override func hoverChanged() {
        super.hoverChanged()
        if allowsShare { needsLayout = true }
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard allowsShare else { return super.accessibilityCustomActions() }
        let action = NSAccessibilityCustomAction(name: screenButton.label) { [weak self] in
            guard let self, self.allowsShare else { return false }
            self.screenButton.onPress?()
            return true
        }
        return (super.accessibilityCustomActions() ?? []) + [action]
    }

    override func updateLayer() {
        performWithTheme { name.setColor(Palette.textSecondary) }
    }
}
