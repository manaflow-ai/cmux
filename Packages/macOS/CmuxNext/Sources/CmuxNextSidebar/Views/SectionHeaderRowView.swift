import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

final class SectionHeaderRowView: SidebarRowView {
    private let glyph = DecorativeImageView()
    /// The machine's own icon (`SidebarMachine.icon`) before the name; hidden without one.
    private let machineIcon = SidebarIconView()
    private let name = SidebarRowView.label(font: SidebarStyle.headerFont)
    private let status = CALayer()
    /// A machine on its way (connecting, reconnecting, installing) draws this spinner where the
    /// dot goes: working state is a spinner, never a pulsing dot. Its animation runs only while it
    /// shows (``StatusIndicatorView/spin(_:)``), and stops as the tone changes or the row is reused.
    private let spinner = StatusIndicatorView.spinner()
    /// "Update needed" after the status dot, for a machine whose cmux-tui
    /// is too old (the tooltip says why).
    private let badge = SidebarRowView.label(font: SidebarStyle.headerFont)
    private(set) var badgeText: String?
    private let chevron = DecorativeImageView()
    let addButton = SidebarIconButton(plus: Strings.newWorkspace)
    private var showsWorkspaceShortcuts = false
    private var terminalButton: SidebarIconButton?
    private var chatButton: SidebarIconButton?
    var onWorkspaceStart: ((SidebarModel.WorkspaceStart) -> Void)?
    /// Screen Sharing from the machine header (Leo: "if theres no easy path to use it then theres no point"):
    /// Share on This Mac, View screen on a Cloud machine; no button on SSH and server machines.
    let screenButton = SidebarIconButton(icon: .remoteDisplay, pointSize: { Metrics.smallIconSize - Metrics.space1 }, label: Strings.viewScreen)
    /// What the screen button sends, nil when it does not show.
    private(set) var screenAction: SidebarIntent?
    /// This Mac shares its screen now: the button shows at rest, in the accent (the sharing badge).
    private(set) var screenShared = false
    /// The machine status dot's color, resolved in `updateLayer`; `working` draws the spinner.
    enum StatusTone { case success, attention, quiet, danger, working }
    private(set) var statusTone: StatusTone?
    private var collapsed = false
    /// No workspaces: nothing to fold, so hover shows no chevron (cx-odqn).
    private var isEmpty = false
    /// The status part of the tooltip, and a Cloud machine's cost, kept so a
    /// hover rewrites the running time and estimate as of that moment.
    private var statusTip: String?
    private var cost: SidebarMachine.Cost?
    var onAdd: (() -> Void)?

    required init(key: SidebarRowKey) {
        super.init(key: key)
        layer?.addSublayer(status)
        [glyph, machineIcon, name, spinner, badge, chevron, addButton, screenButton].forEach(addSubview)
        spinner.isHidden = true
        screenButton.isHidden = true
        // The header's label and AXExpanded say what the glyph and chevron draw.
        addButton.onPress = { [weak self] in self?.onAdd?() }
    }

    override var interactiveSubviews: [NSView] {
        if showsWorkspaceShortcuts, let terminalButton, let chatButton { return [terminalButton, chatButton] }
        return [addButton, screenButton]
    }

    private func configureWorkspaceShortcuts(_ visible: Bool) {
        showsWorkspaceShortcuts = visible
        if visible, terminalButton == nil {
            let terminal = SidebarIconButton(icon: .terminal, pointSize: { Metrics.smallIconSize }, label: Strings.newCloudTerminal)
            let chat = SidebarIconButton(icon: .agentChat, pointSize: { Metrics.smallIconSize }, label: Strings.newCloudChat)
            terminal.themedToolTip = terminal.label
            chat.themedToolTip = chat.label
            terminal.setAccessibilityIdentifier("cmux.sidebar.cloud.newTerminal")
            chat.setAccessibilityIdentifier("cmux.sidebar.cloud.newChat")
            terminal.onPress = { [weak self] in self?.onWorkspaceStart?(.terminal) }
            chat.onPress = { [weak self] in self?.onWorkspaceStart?(.chat) }
            addSubview(terminal)
            addSubview(chat)
            terminalButton = terminal
            chatButton = chat
        }
        terminalButton?.isHidden = !visible
        chatButton?.isHidden = !visible
    }

    private struct Content: Hashable {
        // The section's kind, not its nodes: comparing 1,000 children per
        // reload would defeat the point.
        var kind: SidebarSection.Kind
        var isHostGroup: Bool
        var titlesProjects: Bool
        var collapsed: Bool
        var isEmpty: Bool
        var fontSize: CGFloat
        var iconSize: CGFloat
    }

    func configure(_ section: SidebarSection, row: SidebarRow) {
        let content = Content(
            kind: section.kind, isHostGroup: section.isHostGroup, titlesProjects: row.titlesProjects, collapsed: row.isCollapsed, isEmpty: section.nodes.isEmpty,
            fontSize: SidebarStyle.headerFont.pointSize, iconSize: SidebarStyle.leadingGlyphSide
        )
        guard needsConfigure(content) else { return }
        if case .machine(let machine) = section.kind {
            configureWorkspaceShortcuts(machine.showsWorkspaceShortcuts)
        } else {
            configureWorkspaceShortcuts(false)
        }
        statusTip = nil
        cost = nil
        screenAction = nil
        screenShared = false
        screenButton.isHidden = true
        screenButton.isEnabled = true
        collapsed = row.isCollapsed
        isEmpty = content.isEmpty
        let symbol: IconName
        var title: String
        var ownIcon: WorkspaceIcon?
        switch section.kind {
        case .pinned:
            symbol = .statePinned
            title = Strings.pinned
            statusTone = nil
            badgeText = nil
            themedToolTip = nil
        case let .custom(custom):
            // A document section's own title (sidebar-v2); Pinned draws no header.
            symbol = custom.id == SidebarDocStore.pinnedSection ? .statePinned : .folder
            title = custom.title ?? ""
            statusTone = nil
            badgeText = nil
            themedToolTip = nil
        case let .machine(machine):
            switch machine.kind {
            case .local: symbol = .machineLocal
            case .cloud: symbol = .cloud
            case .ssh, .server: symbol = .machineRemote
            }
            title = machine.name
            ownIcon = machine.icon
            let drawn = Self.drawn(machine)
            statusTone = Self.tone(drawn, hostGroup: section.isHostGroup)
            let words = Self.statusWords(drawn.status)
            badgeText = Self.statusText(drawn.status, hostGroup: section.isHostGroup)
            // A connected Cloud machine draws no dot (Leo 2026-10-30), yet its tooltip still says it is connected.
            statusTip = Self.statusToolTip(words: words, detail: machine.detail, bareDot: badgeText == nil
                && (statusTone != nil || drawn.status == .updateAvailable || machine.kind == .cloud))
            cost = machine.kind == .cloud ? machine.cost : nil
            themedToolTip = Self.machineToolTip(status: statusTip, cost: cost, now: Date())
            setAccessibilityLabel(machine.name + ", " + words)
            setAccessibilityHelp(cost == nil ? machine.detail : themedToolTip)
            screenAction = Self.screenAction(machine)
            screenShared = machine.kind == .local && machine.screenShared
            // Share and View both draw a screen, never the generic share arrow (Leo 2026-11-16).
            screenButton.icon = .remoteDisplay
            screenButton.tintOverride = screenShared ? Palette.accent : nil
            switch machine.kind {
            case .local:
                screenButton.label = screenShared ? Strings.sharingScreen : Strings.shareScreen
            case .cloud:
                screenButton.label = Strings.viewScreen
            case .ssh, .server:
                screenButton.label = Strings.viewScreen
                screenButton.isEnabled = machine.screenActionEnabled
                if !machine.screenActionEnabled { screenButton.label += " — " + Strings.statusOffline }
            }
        }
        // The only machine needs no name or status: the header heads the
        // workspace list, apart from the destinations above it.
        if row.titlesProjects {
            title = Strings.projects
            ownIcon = nil
            statusTone = nil
            badgeText = nil
            statusTip = nil
            cost = nil
            themedToolTip = nil
            setAccessibilityHelp(nil)
        }
        if section.machine == nil || row.titlesProjects { setAccessibilityLabel(title) }
        glyph.image = NSImage.icon(symbol, size: .iconRowSize(forLabelPointSize: SidebarStyle.headerFont.pointSize), style: symbol == .statePinned ? .solid : .line)
        machineIcon.configure(icon: ownIcon)
        name.setString(title)
        name.setFont(SidebarStyle.headerFont)
        badge.setString(badgeText ?? "")
        badge.setFont(SidebarStyle.headerFont)
        chevron.image = SidebarStyle.chevron(collapsed: collapsed)
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
        setAccessibilityExpanded(!collapsed)
        let sectionID = switch section.id {
        case .pinned: "pinned"
        case let .machine(machine): "machine.\(machine.rawValue)"
        case let .custom(custom): "custom.\(custom)"
        }
        setAccessibilityIdentifier("cmux.sidebar.section.\(sectionID)")
        addButton.setAccessibilityIdentifier("cmux.sidebar.section.\(sectionID).newWorkspace")
        screenButton.setAccessibilityIdentifier("cmux.sidebar.section.\(sectionID).screen")
        addButton.isHidden = true
        screenButton.isHidden = screenAction == nil || !(isHovered || screenShared)
        needsLayout = true
        needsDisplay = true
    }

    var allowsAdd = true

    /// The machine's screen control (``SidebarMachine/screenAction``), one rule with the header's right-click rows.
    static func screenAction(_ machine: SidebarMachine) -> SidebarIntent? { machine.screenAction }

    override func updateLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        performWithTheme {
            name.setColor(Palette.textSecondary)
            badge.setColor(Palette.textTertiary)
            glyph.setTint(Palette.textSecondary)
            chevron.setTint(Palette.textTertiary)
            status.backgroundColor = statusTone.flatMap(Self.color)?.cgColor
        }
        status.isHidden = statusTone == nil || statusTone == .working
        let working = statusTone == .working
        spinner.isHidden = !working
        spinner.spin(working)
        CATransaction.commit()
        // A click folds the section: hover shows the row's hover fill, like a workspace row (cx-qno.17).
        performWithTheme { paintFill(isHovered ? Palette.hoverFill : nil) }
    }

    // theme-scoped: called only inside performWithTheme
    private static func color(_ tone: StatusTone) -> NSColor? {
        switch tone {
        case .success: Palette.success
        case .attention: Palette.attention
        case .quiet: Palette.textTertiary
        case .danger: Palette.danger
        case .working: nil
        }
    }

    override func layout() {
        super.layout()
        let b = layoutBounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // Quiet text header: no glyph, the name aligns with row titles.
        glyph.isHidden = true
        name.isHidden = false
        // A machine's own icon leads the name; without one the header stays text only.
        let columns = SidebarStyle.columns(rowWidth: b.width)
        var nameX = columns.lead
        if !machineIcon.isHidden {
            let side = SidebarStyle.leadingGlyphSide
            machineIcon.frame = NSRect(x: nameX, y: (b.height - side) / 2, width: side, height: side)
            nameX = columns.text
        }
        // The add button keeps its slot, so the name never re-truncates on hover.
        // Section actions stay available at rest. Hiding them until hover made
        // the bottom of the sidebar flash as the pointer crossed a header.
        addButton.isHidden = !allowsAdd || showsWorkspaceShortcuts
        let control = SidebarStyle.controlSize
        if showsWorkspaceShortcuts {
            terminalButton?.frame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.midY, side: control, slot: 1)
            chatButton?.frame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.midY, side: control, slot: 0)
        } else if allowsAdd {
            addButton.frame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.midY, side: control, slot: 0)
        }
        // From the trailing edge: +, the screen button, the chevron, each on its own pitch, at rest too. The screen
        // button keeps its slot but draws only on hover, or at rest as the sharing badge (Leo 2026-11-16: nothing on
        // every row at rest); VoiceOver reaches it through the header's custom action.
        let hasScreen = screenAction != nil
        screenButton.isHidden = !(hasScreen && (isHovered || screenShared))
        let screenSlot = showsWorkspaceShortcuts ? 2 : (allowsAdd ? 1 : 0)
        if hasScreen {
            screenButton.frame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.midY, side: control, slot: screenSlot)
        }
        chevron.isHidden = isEmpty
        let chevronSide = SidebarStyle.controlSize
        // Without the add button the chevron takes the trailing column, as a group header's does; with it, the
        // chevron steps one shared pitch left of the add button (and one more past the screen button).
        chevron.frame = SidebarStyle.trailingColumnFrame(rowWidth: b.width, centerY: b.midY,
                                                         side: chevronSide, slot: screenSlot + (hasScreen ? 1 : 0))
        var trailing = columns.trailingEdge(before: chevron.frame)
        let dot = SidebarStyle.dotSize
        status.isHidden = statusTone == nil
        if !status.isHidden {
            status.frame = columns.trailingFrame(before: trailing, centerY: b.midY, size: CGSize(width: dot, height: dot))
            trailing = columns.trailingEdge(before: status.frame)
        }
        status.cornerRadius = dot / 2
        // The spinner takes the dot's place, a little larger so its arc reads at the header's size.
        let spin = Metrics.smallIconSize - Metrics.space1
        spinner.frame = NSRect(x: status.frame.midX - spin / 2, y: (b.height - spin) / 2, width: spin, height: spin)
        badge.isHidden = badgeText == nil
        if !badge.isHidden {
            let bh = ceil(badge.intrinsicContentSize.height)
            let bw = min(ceil(badge.naturalSize.width), max(0, (trailing - nameX) / 2))
            badge.frame = columns.trailingFrame(before: trailing, centerY: b.midY, size: CGSize(width: bw, height: bh))
            badge.frame.origin.y = SidebarStyle.textY(badge, centerY: b.midY)
            trailing = badge.frame.minX - LayoutGrid.base
        }
        let nw = min(ceil(name.naturalSize.width), max(0, trailing - nameX))
        let nh = ceil(name.intrinsicContentSize.height)
        name.frame = NSRect(x: nameX - SidebarStyle.labelCellPadding,
                             y: SidebarStyle.textY(name, centerY: b.midY), width: nw, height: nh)
        needsDisplay = true
    }

    override func hoverChanged() {
        super.hoverChanged()
        // The running time and estimate move with the clock: a hover reads them now.
        if isHovered, cost != nil { themedToolTip = Self.machineToolTip(status: statusTip, cost: cost, now: Date()) }
        needsLayout = true
    }

    /// Whether the fold chevron shows (tests).
    var showsChevron: Bool { !chevron.isHidden }

    /// Whether the machine's own icon shows before the name (tests).
    var showsMachineIcon: Bool { !machineIcon.isHidden }

    /// Whether the header has a first-class screen action, drawn or not (tests and native gallery capture).
    var hasScreenAction: Bool { screenAction != nil }

    /// Whether the screen button draws now: on hover, or as the sharing badge (tests and native gallery capture).
    var showsScreenButton: Bool { !screenButton.isHidden }

    /// The screen button while it hides at rest: VoiceOver's way to Share or View.
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        if showsWorkspaceShortcuts, let terminalButton, let chatButton {
            let commands = [terminalButton, chatButton].map { button in
                NSAccessibilityCustomAction(name: button.label) { [weak button] in
                    guard let button, !button.isHidden, button.isEnabled, let press = button.onPress else { return false }
                    press()
                    return true
                }
            }
            return (super.accessibilityCustomActions() ?? []) + commands
        }
        guard screenAction != nil, screenButton.isEnabled else { return super.accessibilityCustomActions() }
        let action = NSAccessibilityCustomAction(name: screenButton.label) { [weak self] in
            guard let self, self.screenAction != nil, self.screenButton.isEnabled else { return false }
            self.screenButton.onPress?()
            return true
        }
        return (super.accessibilityCustomActions() ?? []) + [action]
    }

    /// The screen action's frame (tests and native gallery geometry capture).
    var screenButtonFrame: NSRect { screenButton.frame }

    /// The disclosure's frame (tests and native gallery geometry capture).
    var chevronFrame: NSRect { chevron.frame }
}

// MARK: - Empty section drop zone
