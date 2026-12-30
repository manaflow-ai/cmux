import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Chrome variant A (decision D-RD4): a floating Liquid Glass pill at the top
/// center of the pane. Host name, path badge with RTT, View/Control toggle
/// (a Cloud machine's desktop: one Take over / Hand back button instead),
/// display picker, quality menu and Stop. The pane shows it on hover, and
/// pins it while no live picture is shown.
final class RemoteHoverToolbar: NSView {
    var onSelectMode: ((RemoteControlMode) -> Void)?
    var onSelectQuality: ((RemoteQualityPreset) -> Void)?
    var onSelectDisplay: ((Int) -> Void)?
    var onStop: (() -> Void)?
    /// A per-kind share button: start sharing, or stop an active kind.
    var onUpstream: ((RemoteUpstreamKind) -> Void)?
    /// More › Keep Toolbar Shown (``RemoteTopBarRules/pin``).
    var onKeepShown: (() -> Void)?
    /// More offers Keep Toolbar Shown (the reveal has a pin).
    var showsKeepShown = false {
        didSet {
            if showsKeepShown != oldValue { appliedUpdateKey = nil }
            moreButton.isHidden = !showsKeepShown
        }
    }
    /// Keep Toolbar Shown's checkmark.
    var keepsShown = false
    /// Stop sits apart from the other controls (``RemoteTopBarRules/leaveApart``), so a click meant for More never ends it.
    var leavesStopApart = false {
        didSet {
            if leavesStopApart != oldValue { appliedUpdateKey = nil }
            spaceStop()
        }
    }

    static let height: CGFloat = 38
    let surface = Glass.makeOverlayPanel(cornerRadius: RemoteHoverToolbar.height / 2, tone: .neutralGlass(.transient))
    private let icon = RemoteChrome.symbol("display", size: 12)
    private let hostLabel = RemoteChrome.label("", size: 12.5, weight: .semibold)
    private let badge = RemotePathBadgeView()
    private let toggle = RemoteModeToggle()
    /// Take over (watching) / Hand back (in control): `RemoteModeControl.takeOver` only.
    let takeOverButton = RemoteChromeButton(title: RemoteViewStrings.takeOver, symbol: RemoteHoverToolbar.takeOverSymbol)
    /// The mode the take-over button asks for when pressed.
    private var takeOverTarget = RemoteControlMode.control
    private struct TakeOverState: Equatable {
        let holding: Bool
        let title: String
        let help: String
    }
    private struct AppliedUpdateKey: Equatable {
        let state: RemotePaneState
        let settings: RemoteDesktopSettings
        let colors: RemotePaneColors
        let showsKeepShown: Bool
        let leavesStopApart: Bool
    }

    private struct AppliedStopSpacingKey: Equatable {
        let leavesStopApart: Bool
        let stopHidden: Bool
        let beforeViewID: ObjectIdentifier?
    }

    private var lastTakeOverState: TakeOverState?
    private var appliedUpdateKey: AppliedUpdateKey?
    private var appliedStopSpacingKey: AppliedStopSpacingKey?
    var onApplyUpdate: (@MainActor () -> Void)?
    var onApplyStopSpacing: (@MainActor () -> Void)?
    private static let takeOverIcon = NSImage.icon(symbol: takeOverSymbol, size: .iconRowSize(forLabelPointSize: 11))
    private static let handBackIcon = NSImage.icon(symbol: handBackSymbol, size: .iconRowSize(forLabelPointSize: 11))
    private let displayButton = RemoteChromeButton(title: RemoteViewStrings.display(1), symbol: "chevron.down")
    private let qualityButton = RemoteChromeButton(title: RemoteViewStrings.quality(.auto), symbol: "dial.medium")
    private let stopButton = RemoteChromeButton(title: RemoteViewStrings.stop, symbol: "stop.fill")
    /// More: Keep Toolbar Shown (and room for what the bar shows as buttons).
    private let moreButton = RemoteChromeButton(title: "", symbol: "ellipsis.circle")
    /// The bar's one row.
    private let row: NSStackView
    static let spacing: CGFloat = 8
    /// The gap before Stop when it sits apart: the 8 pt row spacing and 6 pt more (Mac Screen's `Metrics.space3`).
    static let stopApartSpacing: CGFloat = 14
    private let dividers = [RemoteChrome.divider(), RemoteChrome.divider(), RemoteChrome.divider()]
    private let upstreamButtons: [RemoteUpstreamKind: RemoteChromeButton] = Dictionary(
        uniqueKeysWithValues: RemoteUpstreamKind.allCases.map { ($0, RemoteChromeButton(title: "", symbol: RemoteUpstreamIndicator.symbol($0))) }
    )
    private var sessionViews: [NSView] { [dividers[0], dividers[1], displayButton, qualityButton, stopButton] }
    private var upstreamViews: [NSView] {
        [dividers[2]] + RemoteUpstreamKind.allCases.compactMap { upstreamButtons[$0] }
    }
    private var quality = RemoteQualityPreset.auto

    override init(frame: NSRect) {
        // Built from stored properties only (no computed one reads self before super.init).
        let buttons = upstreamButtons
        var upstream: [NSView] = [dividers[2]]
        for kind in RemoteUpstreamKind.allCases {
            if let button = buttons[kind] { upstream.append(button) }
        }
        row = RemoteChrome.row(
            [icon, hostLabel, badge, dividers[0], toggle, takeOverButton, dividers[1], displayButton, qualityButton]
                + upstream + [moreButton, stopButton],
            spacing: Self.spacing, insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 6))
        super.init(frame: frame)
        row.setCustomSpacing(6, after: icon)
        surface.contentView.addSubview(row)
        surface.translatesAutoresizingMaskIntoConstraints = true
        surface.autoresizingMask = [.width, .height]
        addSubview(surface)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor),
            row.centerYAnchor.constraint(equalTo: surface.contentView.centerYAnchor),
        ])
        displayButton.imagePosition = .imageTrailing
        toggle.onSelect = { [weak self] in self?.onSelectMode?($0) }
        takeOverButton.onPress = { [weak self] in
            guard let self else { return }
            onSelectMode?(takeOverTarget)
        }
        stopButton.onPress = { [weak self] in self?.onStop?() }
        displayButton.onPress = { [weak self] in self?.showDisplayMenu() }
        qualityButton.onPress = { [weak self] in self?.showQualityMenu() }
        moreButton.onPress = { [weak self] in self?.showMoreMenu() }
        moreButton.isHidden = true
        moreButton.setAccessibilityLabel(RemoteViewStrings.more)
        moreButton.setAccessibilityIdentifier("remote.toolbar.more")
        moreButton.themedToolTip = RemoteViewStrings.more
        for (kind, button) in upstreamButtons {
            button.onPress = { [weak self] in self?.onUpstream?(kind) }
        }
        for control in Self.controls(in: self) { control.refusesFirstResponder = true }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The width the content wants (the pane centers the pill at this width).
    var fittingWidth: CGFloat {
        surface.contentView.subviews.first?.fittingSize.width ?? 0
    }

    override func layout() {
        super.layout()
        if surface.frame != bounds { surface.frame = bounds }
    }

    func update(state: RemotePaneState, settings: RemoteDesktopSettings, colors: RemotePaneColors) {
        let key = AppliedUpdateKey(state: state, settings: settings, colors: colors,
                                   showsKeepShown: showsKeepShown, leavesStopApart: leavesStopApart)
        if appliedUpdateKey == key { return }
        appliedUpdateKey = key
        quality = settings.quality
        hostLabel.stringValue = state.hostName
        hostLabel.textColor = colors.textPrimary
        icon.contentTintColor = colors.textSecondary
        badge.isHidden = !settings.showPathBadge
        badge.update(status: state.status, ended: state.isEnded, connectionQuiet: state.quietConnecting, colors: colors)
        for view in sessionViews { view.isHidden = !state.showsSessionControls }
        let takesOver = state.modeControl == .takeOver
        toggle.isHidden = !state.showsSessionControls || takesOver
        takeOverButton.isHidden = !state.showsSessionControls || !takesOver
        toggle.update(selected: state.effectiveMode, colors: colors)
        updateTakeOver(state: state, colors: colors)
        for divider in dividers { divider.layer?.backgroundColor = colors.separator.cgColor }
        qualityButton.title = RemoteViewStrings.quality(settings.quality)
        moreButton.isHidden = !showsKeepShown || !state.showsSessionControls
        for button in [displayButton, qualityButton, moreButton] {
            button.apply(text: colors.textSecondary, hover: colors.hoverFill)
        }
        stopButton.apply(text: colors.danger, hover: colors.hoverFill)
        for view in upstreamViews { view.isHidden = !state.showsUpstreamButtons }
        let upstream = state.upstream
        for (kind, button) in upstreamButtons {
            let on = upstream.active.contains(kind) || upstream.requested.contains(kind)
            button.apply(text: on ? colors.litGlyph : colors.textSecondary, hover: colors.hoverFill, fill: on ? colors.selectionFill : .clear)
            let label = on ? RemoteViewStrings.stopSharing(kind) : RemoteViewStrings.share(kind)
            button.setAccessibilityLabel(label)
            button.themedToolTip = label
        }
        setAccessibilityLabel(RemoteViewStrings.accessibilityPane(state.hostName))
        spaceStop()
        onApplyUpdate?()
    }

    /// The gap before Stop: a stack view drops the spacing after a hidden view, so it goes after the shown one before Stop.
    private func spaceStop() {
        let views = row.arrangedSubviews
        guard let stop = views.firstIndex(of: stopButton) else { return }
        let before = views[..<stop].last(where: { !$0.isHidden })
        let key = AppliedStopSpacingKey(leavesStopApart: leavesStopApart, stopHidden: stopButton.isHidden,
                                        beforeViewID: before.map(ObjectIdentifier.init))
        if appliedStopSpacingKey == key { return }
        appliedStopSpacingKey = key
        for view in views[..<stop] where view !== icon { row.setCustomSpacing(Self.spacing, after: view) }
        guard leavesStopApart, !stopButton.isHidden, let before else {
            onApplyStopSpacing?()
            return
        }
        row.setCustomSpacing(Self.stopApartSpacing, after: before)
        onApplyStopSpacing?()
    }

    /// The gap before Stop (tests).
    var stopGap: CGFloat? {
        let views = row.arrangedSubviews
        guard let stop = views.firstIndex(of: stopButton), let before = views[..<stop].last(where: { !$0.isHidden }) else { return nil }
        return row.customSpacing(after: before)
    }

    static let takeOverSymbol = "hand.raised"
    static let handBackSymbol = "arrow.uturn.backward"

    /// Take over while the person watches (the requested mode is view); Hand back, lit like a
    /// selected segment, while they hold control. It follows the requested mode, so it reads
    /// Hand back through the restart into control too.
    private func updateTakeOver(state: RemotePaneState, colors: RemotePaneColors) {
        let holding = state.requestedMode == .control
        let title = holding ? RemoteViewStrings.handBack : RemoteViewStrings.takeOver
        let help = holding ? RemoteViewStrings.handBackHelp : RemoteViewStrings.takeOverHelp
        let nextState = TakeOverState(holding: holding, title: title, help: help)
        if lastTakeOverState != nextState {
            lastTakeOverState = nextState
            takeOverTarget = holding ? .view : .control
            takeOverButton.title = title
            let nextIcon = holding ? Self.handBackIcon : Self.takeOverIcon
            if takeOverButton.image !== nextIcon { takeOverButton.image = nextIcon }
            takeOverButton.setAccessibilityLabel(title)
            takeOverButton.setAccessibilityHelp(help)
            takeOverButton.themedToolTip = help
        }
        takeOverButton.apply(text: holding ? colors.textPrimary : colors.textSecondary, hover: colors.hoverFill,
                             fill: holding ? colors.selectionFill : .clear)
    }

    /// Whether the pane shows the toolbar. A faded toolbar stays in the view tree, so Accessibility
    /// still reaches Take over, but takes no clicks and no keyboard focus: they belong to the host.
    var isRevealed = false {
        didSet {
            guard isRevealed != oldValue else { return }
            for control in Self.controls(in: self) { control.refusesFirstResponder = !isRevealed }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isRevealed ? super.hitTest(point) : nil
    }

    /// Whether the window's keyboard focus is on one of the toolbar's controls.
    var holdsFocus: Bool {
        (window?.firstResponder as? NSView)?.isDescendant(of: self) ?? false
    }

    private static func controls(in view: NSView) -> [NSControl] {
        view.subviews.flatMap { ($0 as? NSControl).map { [$0] } ?? controls(in: $0) }
    }

    /// The take-over button's title (tests).
    var takeOverTitle: String? { takeOverButton.isHidden ? nil : takeOverButton.title }

    /// Whether the take-over button takes keyboard focus (tests).
    var takeOverTakesFocus: Bool { !takeOverButton.refusesFirstResponder }

    /// Presses the take-over button (tests).
    func pressTakeOver() { takeOverButton.onPress?() }

    /// Placeholder until the host reports its display list (multi-monitor is phase 2).
    private func showDisplayMenu() {
        let menu = NSMenu()
        let current = NSMenuItem(title: RemoteViewStrings.display(1), action: nil, keyEquivalent: "")
        current.state = .on
        menu.addItem(current)
        menu.addItem(.separator())
        let placeholder = NSMenuItem(title: RemoteViewStrings.displayPlaceholder, action: nil, keyEquivalent: "")
        placeholder.isEnabled = false
        menu.addItem(placeholder)
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(in: displayButton, gap: PopupPlacement.defaultGap), in: displayButton)
    }

    /// More: Keep Toolbar Shown, checked while it is on.
    private func showMoreMenu() {
        let menu = NSMenu()
        let keep = RemoteMenuTarget.item(title: RemoteViewStrings.keepToolbarShown) { [weak self] in self?.onKeepShown?() }
        keep.state = keepsShown ? .on : .off
        keep.setAccessibilityIdentifier("remote.keepToolbarShown")
        menu.addItem(keep)
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(in: moreButton, gap: PopupPlacement.defaultGap), in: moreButton)
    }

    /// Presses More › Keep Toolbar Shown (tests).
    func pressKeepShown() { onKeepShown?() }

    /// Whether More shows (tests).
    var showsMore: Bool { !moreButton.isHidden }

    private func showQualityMenu() {
        let menu = NSMenu()
        for preset in RemoteQualityPreset.allCases {
            let item = RemoteMenuTarget.item(title: RemoteViewStrings.quality(preset)) { [weak self] in self?.onSelectQuality?(preset) }
            item.state = preset == quality ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(in: qualityButton, gap: PopupPlacement.defaultGap), in: qualityButton)
    }
}

/// The target of a menu item that runs a closure.
final class RemoteMenuTarget: NSObject {
    private let handler: () -> Void

    init(handler: @escaping () -> Void) {
        self.handler = handler
        super.init()
    }

    @objc func run() { handler() }

    /// A row that runs `handler`: the toolbar's own view state (quality, keep shown), which no registry action owns.
    /// The one closure row this file's baseline allows (scripts/cmux-next/check-menu-actions-baseline.txt).
    static func item(title: String, handler: @escaping () -> Void) -> NSMenuItem {
        let target = RemoteMenuTarget(handler: handler)
        let item = NSMenuItem(title: title, action: #selector(RemoteMenuTarget.run), keyEquivalent: "")
        item.target = target
        // The menu item keeps its target alive while the menu exists.
        item.representedObject = target
        return item
    }
}
