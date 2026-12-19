public import AppKit
import CmuxNextDesign
import QuartzCore

/// Compact single-row native Team Switcher mounted in `SidebarView.headerAccessory` ONLY when `labs.teamsCollab` is on.
///
/// Replaces the standalone second rail: fits narrow (~210 pt) and wide (~340 pt) primary sidebars cleanly with
/// quiet cmux typography, constant font weight (zero hover layout shift), subtle presence summary, and a native
/// `NSMenu` for team switching and explicit remote workspace sharing.
@MainActor
public final class CollabSidebarTeamHeaderView: NSView {
    public var onSelectTeam: ((String) -> Void)?
    public var onShareRemoteWorkspace: (() -> Void)?
    public var onRefresh: (() -> Void)?

    private let switcherRow = NSView()
    private let monogramCircle = NSView()
    private let monogramLabel = NSTextField(labelWithString: "")
    private let teamNameLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private let presenceSummary = NSTextField(labelWithString: "")
    private let shareButton = CollabChromeButton(
        title: "",
        symbolName: "square.and.arrow.up",
        accessibilityLabel: CollabStrings.shareRemoteWorkspace
    )
    private let hairline = CALayer()
    private var isSwitcherHovered = false { didSet { if isSwitcherHovered != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?
    private var currentState = CollabState(isEnabled: false)
    private let menuActions = CollabMenuActions()

    private static let standardRowHeight: CGFloat = 32
    private static let compactRowHeight: CGFloat = 28

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("cmux.collab.sidebar.teamHeader")

        switcherRow.wantsLayer = true
        switcherRow.layer?.cornerRadius = Metrics.tabCornerRadius
        addSubview(switcherRow)

        monogramCircle.wantsLayer = true
        monogramCircle.layer?.cornerRadius = Metrics.controlCornerRadius
        switcherRow.addSubview(monogramCircle)

        monogramLabel.font = Typography.caption
        monogramLabel.alignment = .center
        monogramCircle.addSubview(monogramLabel)

        teamNameLabel.font = Typography.body
        teamNameLabel.lineBreakMode = .byTruncatingTail
        teamNameLabel.maximumNumberOfLines = 1
        teamNameLabel.usesSingleLineMode = true
        switcherRow.addSubview(teamNameLabel)

        chevronView.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)
        chevronView.symbolConfiguration = .init(pointSize: Metrics.smallIconSize - 3, weight: TypeScale.emphasis)
        chevronView.imageScaling = .scaleProportionallyDown
        switcherRow.addSubview(chevronView)

        presenceSummary.font = Typography.captionDigits
        presenceSummary.lineBreakMode = .byClipping
        presenceSummary.maximumNumberOfLines = 1
        presenceSummary.usesSingleLineMode = true
        switcherRow.addSubview(presenceSummary)

        shareButton.toolTip = CollabStrings.shareRemoteWorkspace
        shareButton.setAccessibilityIdentifier("cmux.collab.sidebar.shareButton")
        shareButton.onPress = { [weak self] in self?.onShareRemoteWorkspace?() }
        addSubview(shareButton)

        hairline.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull()]
        layer?.addSublayer(hairline)
        isHidden = true
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override public var isFlipped: Bool { true }
    nonisolated override public var wantsUpdateLayer: Bool { true }

    override public var fittingSize: NSSize {
        let h: CGFloat = isHidden ? 0 : (currentState.sidebarVariant.usesCompactHeaderHeight ? Self.compactRowHeight : Self.standardRowHeight)
        return NSSize(width: NSView.noIntrinsicMetric, height: h)
    }

    public func update(state: CollabState) {
        let previousHeight = fittingSize.height
        currentState = state
        let shouldHide = !state.isEnabled || !state.sidebarVariant.isEnabled
        if isHidden != shouldHide || fittingSize.height != previousHeight {
            isHidden = shouldHide
            superview?.needsLayout = true
        }
        guard !shouldHide else { return }
        let team = state.selectedTeam
        monogramLabel.stringValue = team?.monogram ?? "T"
        teamNameLabel.stringValue = team?.name ?? CollabStrings.teamsTitle
        let onlineCount = Set(state.presenceByChannel.values.flatMap { $0 }.filter { $0.state == .online }.map(\.id)).count
        let showOnline = state.sidebarVariant.showsHeaderPresenceSummary && onlineCount > 0
        presenceSummary.stringValue = showOnline ? "● \(onlineCount)" : ""
        presenceSummary.isHidden = !showOnline
        setAccessibilityLabel(teamNameLabel.stringValue)
        needsLayout = true
        needsDisplay = true
    }

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override public func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        isSwitcherHovered = switcherRow.frame.contains(pt)
    }

    override public func mouseExited(with event: NSEvent) {
        isSwitcherHovered = false
    }

    override public func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard switcherRow.frame.contains(pt) else { return super.mouseDown(with: event) }
        presentTeamMenu()
    }

    private func presentTeamMenu() {
        let menu = NSMenu()
        menuActions.reset()
        if currentState.teams.isEmpty {
            let empty = NSMenuItem(title: CollabStrings.noTeamsTitle, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for team in currentState.teams {
                let suffix = team.unreadCount > 0 ? " (\(team.unreadCount))" : ""
                let item = menuActions.makeItem(title: "\(team.name)\(suffix)") { [weak self] in
                    self?.onSelectTeam?(team.id)
                }
                item.state = (team.id == currentState.selectedTeam?.id) ? .on : .off
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        menu.addItem(menuActions.makeItem(title: CollabStrings.shareRemoteWorkspace) { [weak self] in
            self?.onShareRemoteWorkspace?()
        })
        menu.addItem(menuActions.makeItem(title: CollabStrings.refresh) { [weak self] in
            self?.onRefresh?()
        })
        menu.popUp(positioning: nil, at: NSPoint(x: switcherRow.frame.minX, y: switcherRow.frame.maxY + 2), in: self)
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
        needsDisplay = true
    }

    public func applyTheme() {
        performWithTheme {
            monogramLabel.textColor = Palette.textPrimary
            teamNameLabel.textColor = Palette.textPrimary
            chevronView.contentTintColor = Palette.textTertiary
            presenceSummary.textColor = Palette.success
            shareButton.applyTheme()
        }
    }

    override public func updateLayer() {
        performWithTheme {
            switcherRow.layer?.backgroundColor = isSwitcherHovered ? Palette.hoverFill.cgColor : NSColor.clear.cgColor
            monogramCircle.layer?.backgroundColor = Palette.selectionFill.cgColor
            hairline.backgroundColor = Palette.separator.withAlphaComponent(0.55).cgColor
        }
    }

    override public func layout() {
        super.layout()
        let b = bounds
        guard !isHidden, b.width > 0 else { return }
        let inset = Metrics.space2
        let shareSide: CGFloat = 24
        shareButton.frame = NSRect(x: b.width - inset - shareSide, y: (b.height - shareSide) / 2, width: shareSide, height: shareSide)

        let rowX = inset
        let rowW = max(0, shareButton.frame.minX - rowX - Metrics.space1)
        let rowH: CGFloat = 26
        switcherRow.frame = NSRect(x: rowX, y: (b.height - rowH) / 2, width: rowW, height: rowH)

        let badgeSide: CGFloat = 18
        monogramCircle.frame = NSRect(x: Metrics.space1, y: (rowH - badgeSide) / 2, width: badgeSide, height: badgeSide)
        let monoH = ceil(monogramLabel.intrinsicContentSize.height)
        monogramLabel.frame = NSRect(x: 0, y: (badgeSide - monoH) / 2, width: badgeSide, height: monoH)

        let chevronW: CGFloat = 10
        let showsPresence = !presenceSummary.stringValue.isEmpty && b.width >= 255
        presenceSummary.isHidden = !showsPresence
        let presenceSize = presenceSummary.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: rowH))
        let presenceW: CGFloat = showsPresence ? ceil(presenceSize.width) + 2 : 0

        var rightX = rowW - Metrics.space1
        if showsPresence {
            let ph = ceil(presenceSize.height)
            presenceSummary.frame = NSRect(x: rightX - presenceW, y: (rowH - ph) / 2, width: presenceW, height: ph)
            rightX = presenceSummary.frame.minX - Metrics.space1
        }

        let nameX = monogramCircle.frame.maxX + Metrics.space1 + 2
        let maxNameW = max(24, rightX - nameX - chevronW - Metrics.space1)
        let nameSize = teamNameLabel.sizeThatFits(NSSize(width: CGFloat.greatestFiniteMagnitude, height: rowH))
        let naturalNameW = ceil(nameSize.width) + 2
        let nameW = min(maxNameW, naturalNameW)
        let nameH = ceil(nameSize.height)
        teamNameLabel.frame = NSRect(x: nameX, y: (rowH - nameH) / 2, width: nameW, height: nameH)
        chevronView.frame = NSRect(x: teamNameLabel.frame.maxX + 3, y: (rowH - 11) / 2, width: chevronW, height: 11)

        hairline.frame = CGRect(x: inset, y: b.height - Metrics.lineWidth(1), width: max(0, b.width - inset * 2), height: Metrics.lineWidth(1))
    }
}

@MainActor
private final class CollabMenuActions: NSObject {
    private var handlers: [Int: () -> Void] = [:]
    private var nextTag = 1

    func reset() {
        handlers.removeAll()
        nextTag = 1
    }

    func makeItem(title: String, action: @escaping () -> Void) -> NSMenuItem {
        let tag = nextTag
        nextTag += 1
        handlers[tag] = action
        let item = NSMenuItem(title: title, action: #selector(handle(_:)), keyEquivalent: "")
        item.target = self
        item.tag = tag
        return item
    }

    @objc private func handle(_ sender: NSMenuItem) {
        handlers[sender.tag]?()
    }
}
