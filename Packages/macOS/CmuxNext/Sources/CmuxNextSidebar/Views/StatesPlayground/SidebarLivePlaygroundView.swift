import AppKit
import CmuxNextDesign

/// Interactive Sidebar States Playground (`debug.sidebarStatesPlayground`): hosts two real, live
/// `SidebarView` instances side-by-side (light and dark) with sample workspaces, groups, pinned rows,
/// favicons, and working/unread states.
@MainActor
final class SidebarLivePlaygroundView: NSView, NSWindowDelegate {
    private let design: DesignSettings
    private let onOpenMatrix: () -> Void
    private(set) var panes: [SidebarLivePane] = []
    private let densityControl = NSSegmentedControl()
    private let textSizeControl = NSSegmentedControl()
    private let busyUnreadPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var savedDisplay: (density: SidebarDensity, textSize: SidebarTextSize)?

    init(design: DesignSettings, themes: SidebarStatesPlaygroundThemes, onOpenMatrix: @escaping () -> Void) {
        self.design = design
        self.onOpenMatrix = onOpenMatrix
        super.init(frame: NSRect(x: 0, y: 0, width: 740, height: 840))
        buildColumns(themes: themes, below: buildControls())
        syncControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    static func makeWindow(design: DesignSettings, themes: SidebarStatesPlaygroundThemes, onOpenMatrix: @escaping () -> Void) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 740, height: 840),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = Strings.statesPlaygroundTitle
        window.minSize = NSSize(width: 660, height: 560)
        let content = SidebarLivePlaygroundView(design: design, themes: themes, onOpenMatrix: onOpenMatrix)
        window.contentView = content
        window.delegate = content
        window.isReleasedWhenClosed = false
        window.center()
        return window
    }

    func windowWillClose(_ notification: Notification) { restoreDesignIfEdited() }

    func syncControls() {
        densityControl.selectedSegment = SidebarDensity.allCases.firstIndex(of: design.sidebarSections.density) ?? 0
        textSizeControl.selectedSegment = SidebarTextSize.allCases.firstIndex(of: design.sidebarSections.textSize) ?? 0
        busyUnreadPopup.selectItem(at: SidebarBusyUnreadMark.allCases.firstIndex(of: SidebarBusyUnreadMark.tunable.value) ?? 0)
    }

    func restoreDesignIfEdited() {
        guard let saved = savedDisplay else { return }
        design.sidebarSections.density = saved.density
        design.sidebarSections.textSize = saved.textSize
        savedDisplay = nil
    }

    private func setupSegments(_ control: NSSegmentedControl, labels: [String], action: Selector) {
        control.controlSize = .small
        control.segmentStyle = .rounded
        control.trackingMode = .selectOne
        control.segmentCount = labels.count
        for (i, label) in labels.enumerated() { control.setLabel(label, forSegment: i) }
        control.target = self
        control.action = action
    }

    private func buildControls() -> NSView {
        setupSegments(densityControl, labels: SidebarDensity.allCases.map { $0.rawValue.capitalized }, action: #selector(densityChanged))
        setupSegments(textSizeControl, labels: SidebarTextSize.allCases.map { $0.rawValue.capitalized }, action: #selector(textSizeChanged))
        busyUnreadPopup.controlSize = .small
        busyUnreadPopup.addItems(withTitles: SidebarBusyUnreadMark.allCases.map(\.tunableTitle))
        busyUnreadPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        busyUnreadPopup.target = self
        busyUnreadPopup.action = #selector(busyUnreadChanged)

        let reset = NSButton(title: "Reset", target: self, action: #selector(resetSamples))
        let matrix = NSButton(title: "Matrix…", target: self, action: #selector(openMatrix))
        for button in [reset, matrix] { button.controlSize = .small }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let bar = NSStackView(views: [densityControl, textSizeControl, busyUnreadPopup, spacer, reset, matrix])
        bar.alignment = .centerY
        bar.spacing = Metrics.space2
        bar.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bar)
        addSubview(divider)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space3),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space4),
            divider.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: Metrics.space3),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        return divider
    }

    private func buildColumns(themes: SidebarStatesPlaygroundThemes, below divider: NSView) {
        let expanded = design.sidebarSections.density == .expanded
        let columns: [NSView] = SidebarStatesPlaygroundAppearance.allCases.map { appearance in
            let caption = NSTextField(labelWithString: appearance.title)
            caption.font = Typography.caption
            caption.textColor = .secondaryLabelColor
            let pane = SidebarLivePane(appearance: appearance, themes: themes, design: design, model: Self.sampleModel(expanded: expanded))
            panes.append(pane)
            let col = NSStackView(views: [caption, pane])
            col.orientation = .vertical
            col.alignment = .leading
            col.spacing = Metrics.space2
            pane.widthAnchor.constraint(equalToConstant: 280).isActive = true
            return col
        }
        let row = NSStackView(views: columns)
        row.alignment = .top
        row.spacing = Metrics.space6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: Metrics.space4),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space4),
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
        ])
        for pane in panes { pane.bottomAnchor.constraint(equalTo: row.bottomAnchor).isActive = true }
    }

    @objc private func densityChanged() {
        guard SidebarDensity.allCases.indices.contains(densityControl.selectedSegment) else { return }
        if savedDisplay == nil { savedDisplay = (design.sidebarSections.density, design.sidebarSections.textSize) }
        design.sidebarSections.density = SidebarDensity.allCases[densityControl.selectedSegment]
    }

    @objc private func textSizeChanged() {
        guard SidebarTextSize.allCases.indices.contains(textSizeControl.selectedSegment) else { return }
        if savedDisplay == nil { savedDisplay = (design.sidebarSections.density, design.sidebarSections.textSize) }
        design.sidebarSections.textSize = SidebarTextSize.allCases[textSizeControl.selectedSegment]
    }

    @objc private func busyUnreadChanged() {
        guard SidebarBusyUnreadMark.allCases.indices.contains(busyUnreadPopup.indexOfSelectedItem) else { return }
        let mark = SidebarBusyUnreadMark.allCases[busyUnreadPopup.indexOfSelectedItem]
        _ = TunableStore.shared.set(SidebarBusyUnreadMark.tunable.key, mark == SidebarBusyUnreadMark.tunable.defaultValue ? nil : mark.tunableValue)
    }

    @objc private func resetSamples() {
        let expanded = design.sidebarSections.density == .expanded
        for pane in panes { pane.replaceSidebar(model: Self.sampleModel(expanded: expanded)) }
    }

    @objc private func openMatrix() { onOpenMatrix() }

    static func sampleModel(expanded: Bool) -> SidebarModel {
        let model = SidebarStatesPlaygroundFixture().model(expanded: expanded)
        let pinBusyID = LayoutItemID("sp_pin_busy")
        if let idx = model.layout.sections.firstIndex(where: { $0.id == SidebarLayoutDocument.pinnedSectionID }) {
            model.layout.sections[idx].items.append(LayoutItem(id: pinBusyID, ref: .workspace("sp-pinned-busy")))
        }
        model.itemInfo[SidebarStatesPlaygroundFixture.pin]?.leadingPin = true
        var pinBusy = SidebarItemInfo(title: "Deploy monitor", symbol: "textformat")
        pinBusy.textOnly = true
        pinBusy.leadingPin = true
        pinBusy.activity = .working
        pinBusy.unreadDot = true
        model.itemInfo[pinBusyID] = pinBusy

        func row(_ id: String, _ title: String, unread: UnreadState = .none, program: Bool = false) -> SidebarWorkspace {
            var ws = SidebarWorkspace(id: WorkspaceID(id), title: title, directory: "~/fun/cmux", branch: "feat-cmux-next",
                                      agentWorking: true, kind: .terminal, unread: unread, activity: .working)
            ws.activityFromProgram = program
            return ws
        }
        let sel = row("sp-busy-unread-sel", "shadow looks bad", unread: .dot, program: true)
        let sessions = SidebarGroup(id: GroupID("sp-sessions"), name: "12/7/26 sessions", color: .red, isCollapsed: false, isPinned: true,
                                    workspaces: [sel, row("sp-busy-unread", "chat gui minimize iteration speed", unread: .dot),
                                                 row("sp-busy-only", "Fix cookie loss after nightly update")])
        let drop: Set<WorkspaceID> = [SidebarStatesPlaygroundFixture.hovered, SidebarStatesPlaygroundFixture.renaming]
        var sections = model.sections
        if let idx = sections.firstIndex(where: { $0.id == .machine(.local) }) {
            sections[idx].nodes = [.group(sessions)] + sections[idx].nodes.filter {
                if case let .workspace(ws) = $0 { return !drop.contains(ws.id) }
                return true
            }
        }
        model.sections = sections
        model.activeWorkspaceID = sel.id
        model.selection = [sel.id]
        return model
    }
}

@MainActor
final class SidebarLivePane: NSView {
    let appearanceKind: SidebarStatesPlaygroundAppearance
    private let design: DesignSettings
    private let scope = ThemeScope(level: .room)
    private(set) var sidebar: SidebarView

    init(appearance: SidebarStatesPlaygroundAppearance, themes: SidebarStatesPlaygroundThemes, design: DesignSettings, model: SidebarModel) {
        self.appearanceKind = appearance
        self.design = design
        self.sidebar = SidebarView(model: model, design: design)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        if let theme = themes.theme(appearance) { scope.setOverride(theme.spec, input: theme.input, animated: false) }
        scope.root(self)
        self.appearance = appearance.appearance
        mount(sidebar)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if appearance?.name != appearanceKind.appearance?.name { appearance = appearanceKind.appearance }
        needsDisplay = true
    }

    override func updateLayer() {
        // glass-opaque-allow: stand-in window backdrop behind the real sidebar in the playground.
        layer?.backgroundColor = scope.perform { Palette.windowBackground.withAlphaComponent(1).cgColor }
        layer?.borderColor = scope.perform { Palette.separator.cgColor }
        layer?.borderWidth = 1
        layer?.cornerRadius = Metrics.surfaceCornerRadius
        layer?.masksToBounds = true
    }

    func replaceSidebar(model: SidebarModel) {
        sidebar.removeFromSuperview()
        sidebar = SidebarView(model: model, design: design)
        mount(sidebar)
    }

    private func mount(_ view: SidebarView) {
        view.headerHasWindowControls = false
        view.titlebarHeightOverride = 0
        view.list.onGroupEditorItem = { _, _ in }
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor),
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        view.renderNow()
    }
}
