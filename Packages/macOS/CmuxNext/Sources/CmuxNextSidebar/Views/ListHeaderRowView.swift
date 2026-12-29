import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// A list's header (`SidebarRowKey.listHeader`): "Projects" or "Recents", in the sidebar's
/// quiet heading style. Projects also exposes This Mac's Share action, on hover or as the sharing badge while this
/// Mac shares; no menu, fold, or drop target.
final class ListHeaderRowView: SidebarRowView {
    private struct Content: Hashable {
        let header: SidebarListHeader
        let count: Int
        let sharesLocalScreen: Bool
        let sharing: Bool
        let font: NSFont
    }

    struct LayoutKey: Equatable {
        let bounds: NSRect
        let lead: CGFloat
        let scale: CGFloat
        let allowsShare: Bool
        let showsButton: Bool
        let controlSize: CGFloat
        let font: NSFont?
        let text: String
    }

    let screenButton = SidebarIconButton(icon: .remoteDisplay, pointSize: { Metrics.smallIconSize - Metrics.space1 }, label: Strings.shareScreen)
    var allowsShare = false {
        didSet {
            if allowsShare != oldValue {
                appliedLayoutKey = nil
                needsLayout = true
            }
        }
    }
    /// This Mac shares its screen now: the button shows at rest, in the accent (the sharing badge).
    private(set) var sharing = false
    private(set) var appliedLayoutKey: LayoutKey?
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
        let font = SidebarStyle.headerFont
        let nextAllowsShare = sharesLocalScreen && header != .recents
        let nextSharing = nextAllowsShare && sharing
        let content = AnyHashable(Content(header: header, count: count, sharesLocalScreen: sharesLocalScreen,
                                          sharing: sharing, font: font))
        guard allowsShare != nextAllowsShare || self.sharing != nextSharing || configuredContent != content else { return }
        configuredContent = content
        allowsShare = nextAllowsShare
        self.sharing = nextSharing
        screenButton.tintOverride = self.sharing ? Palette.accent : nil
        screenButton.label = self.sharing ? Strings.sharingScreen : Strings.shareScreen
        let title = switch header {
        case .projects: Strings.projects
        case .recents: Strings.recents
        }
        name.setString(title)
        name.setFont(font)
        setAccessibilityElement(true)
        setAccessibilityRole(allowsShare ? .group : .staticText)
        setAccessibilityLabel("\(title), \(Strings.groupCount(count))")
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
        let showsButton = allowsShare && (isHovered || sharing)
        let controlSize = SidebarStyle.controlSize
        let scale = window?.backingScaleFactor ?? 2
        let key = LayoutKey(bounds: b, lead: x, scale: scale, allowsShare: allowsShare, showsButton: showsButton,
                            controlSize: controlSize, font: name.font, text: name.stringValue)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        let h = ceil(name.intrinsicContentSize.height)
        // The button keeps its slot (the name never re-truncates) and draws on hover or as the sharing badge only
        // (Leo 2026-11-16: nothing at rest); VoiceOver reaches it through the header's custom action.
        if screenButton.isHidden != !showsButton { screenButton.isHidden = !showsButton }
        let buttonFrame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.midY, side: controlSize, slot: 0)
        if screenButton.frame != buttonFrame { screenButton.frame = buttonFrame }
        let trailing = allowsShare ? buttonFrame.minX - Metrics.space2 : b.width - Metrics.space2
        let nameFrame = NSRect(x: x, y: SidebarStyle.textY(name, centerY: b.midY), width: max(0, trailing - x), height: h)
        if name.frame != nameFrame { name.frame = nameFrame }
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
