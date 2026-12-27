import AppKit
import CmuxNextActions
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextLayout

/// One machine of the Cloud v1 pane, as classic's tree drew it: its name (a click folds it, a pull moves it in the list), New
/// Workspace and its menu (the ⋮ button and a right-click), then its workspaces, which open to what they hold, and its tabs.
final class ClassicCloudMachineRow: NSView {
    /// What the row shows, read above the list.
    nonisolated struct Machine: Identifiable, Equatable, Sendable {
        nonisolated struct Workspace: Identifiable, Equatable, Sendable {
            /// A terminal or a browser of the workspace.
            nonisolated struct Tab: Identifiable, Equatable, Sendable {
                let id, name: String
                var isBrowser = false
                /// The window's own: the machine keeps no name for it, and no other window lists it.
                var isWindowOwn = false
            }
            let id, name: String
            var tabs: [Tab] = []
            /// Whether its tabs are listed.
            var isOpen = false
            /// Whether the window shows it: its tabs can be pulled into its panes.
            var isCurrent = false
            var currentTab: String?
        }
        let id, name: String
        var state: ClassicCloudMachineSession.State
        var workspaces: [Workspace]
        var details = ClassicCloudMachineDetails()
        var limits = ClassicCloudLimits()
        var isPinned = false
        /// Whether it may move up and down the list.
        var moves = (up: false, down: false)
        var tabs = ClassicCloudDetailsView.Content()
        /// What is used of the machine, and what its agents used; nil: classic has no reading.
        var gauges: [ClassicCloudDetailsView.Content.Gauge] = []
        var usage: String?

        static func == (a: Self, b: Self) -> Bool {
            a.id == b.id && a.name == b.name && a.state == b.state && a.workspaces == b.workspaces && a.details == b.details
                && a.limits == b.limits && a.isPinned == b.isPinned && a.moves == b.moves && a.tabs == b.tabs && a.gauges == b.gauges && a.usage == b.usage
        }
    }

    enum Action: Equatable {
        case fold, open, newWorkspace, show(String), toggle(String), showTab(String), tab(ClassicCloudDetailsView.Tab)
        case newTerminal, newTerminalIn(String), newDisplay, display(Int, ClassicCloudPlace = .browser)
        /// One of the app's own actions, on a workspace or tab of the machine.
        case perform(ActionID, Target)
        case pause, restart, rename, delete, refresh, refreshTabs, status, checkpoint, fork
        case pin(Bool), move(Int), place(Int), resize(ClassicCloudResize), network, keepAgentsUpdated(Bool)
        case desktop, fullClient, openPort(Int, ClassicCloudPlace = .browser), copyDisplayLink(Int), copyPortLink(Int), copy(String)
    }

    /// The rows under a machine the app's own actions take.
    enum Target: Equatable { case workspace(String), tab(String) }

    private(set) var machine: Machine
    private var isFolded = false
    private let act: (Action, String) -> Void
    private let nameLabel = NSTextField(labelWithString: "")
    private lazy var foldButton = ClassicCloudPressButton(label: machine.name)
    private lazy var openButton = ClassicCloudPressButton(label: machine.name)
    private let addButton = PlusButton(label: ClassicCloudStrings.newWorkspace)
    private let moreButton = OverflowButton(label: ClassicCloudStrings.more)
    private let rows = NSStackView()
    private let workspaces = ClassicCloudRowList()
    private let tabs = ClassicCloudDetailsView()

    init(machine: Machine, act: @escaping (Action, String) -> Void) {
        (self.machine, self.act) = (machine, act)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func build() {
        foldButton.imagePosition = .imageOnly
        foldButton.onPress = { [weak self] in self?.send(.fold) }
        openButton.onPress = { [weak self] in self?.send(.fold) }
        openButton.onDrag = { [weak self] in
            guard let self else { return }
            drag(machine.id, as: ClassicCloudMachineColumn.dragType, picture: openButton, event: $0)
        }
        openButton.setAccessibilityIdentifier("cmux.classicCloud.machine.\(machine.id)")
        moreButton.setAccessibilityIdentifier("cmux.classicCloud.more.\(machine.id)")
        moreButton.pressMenu = { [weak self] in self?.contextMenu() }

        addButton.setAccessibilityIdentifier("cmux.classicCloud.add.\(machine.id)")
        addButton.target = self
        addButton.action = #selector(addPressed)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        openButton.addSubview(nameLabel)

        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0
        for view in [workspaces, tabs] {
            rows.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        workspaces.onPress = { [weak self] in self?.pressRow($0) }
        workspaces.onToggle = { [weak self] id in if case .workspace(let id) = Self.target(id) { self?.send(.toggle(id)) } }
        workspaces.menuFor = { [weak self] in self?.rowMenu($0) }
        workspaces.onButton = { [weak self] in self?.pressButton($1, on: $0) }
        workspaces.onDrag = { [weak self] id, event, view in if case .tab(let tab) = Self.target(id) { self?.drag(tab, as: LayoutTabDrag.pasteboardType, picture: view, event: event) } }
        tabs.onTab = { [weak self] in self?.send(.tab($0)) }
        tabs.list.onPress = { [weak self] in self?.pressDetail($0) }
        tabs.list.menuFor = { [weak self] in self?.detailMenu($0) }
        tabs.list.onButton = { [weak self] id, button in if button == ClassicCloudDetailsView.close { self?.send(.perform("closeTab", .tab(id))) } else { self?.pressDetail(id) } }
        tabs.list.onDrag = { [weak self] in self?.drag($0, as: LayoutTabDrag.pasteboardType, picture: $2, event: $1) }
        tabs.strip.menuOnRightClick = { [weak self] in self?.tabsMenu() }
        for view in [addButton, moreButton, rows] { view.translatesAutoresizingMaskIntoConstraints = false }
        for view in [openButton, foldButton, addButton, moreButton, rows] { addSubview(view) }
        let slot = ClassicCloudRowList.slot
        NSLayoutConstraint.activate([
            openButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space2),
            openButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space2),
            openButton.topAnchor.constraint(equalTo: topAnchor),
            openButton.heightAnchor.constraint(equalToConstant: 26),
            foldButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space4),
            foldButton.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            foldButton.widthAnchor.constraint(equalToConstant: slot), foldButton.heightAnchor.constraint(equalToConstant: slot),
            nameLabel.leadingAnchor.constraint(equalTo: foldButton.trailingAnchor, constant: ClassicCloudRowList.chevronGap),
            nameLabel.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -Metrics.space2),
            moreButton.trailingAnchor.constraint(equalTo: openButton.trailingAnchor, constant: -Metrics.space1),
            rows.topAnchor.constraint(equalTo: openButton.bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space3),
            addButton.trailingAnchor.constraint(equalTo: moreButton.leadingAnchor),
        ])
        for button in [addButton, moreButton] {
            NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 22), button.heightAnchor.constraint(equalToConstant: 22),
                                         button.centerYAnchor.constraint(equalTo: openButton.centerYAnchor)])
        }
        showMachine()
        showWorkspaces()
    }

    func update(_ next: Machine, isFolded: Bool) {
        guard next != machine || isFolded != self.isFolded else { return }
        (machine, self.isFolded) = (next, isFolded)
        showMachine()
        showWorkspaces()
        applyColors()
    }

    private func showMachine() {
        nameLabel.stringValue = machine.name
        let label = "\(machine.name), \(ClassicCloudStrings.state(machine.state))"
        foldButton.setAccessibilityLabel(machine.name)
        openButton.setAccessibilityLabel(label)
        openButton.themedToolTip = toolTipText
        openButton.setAccessibilityHelp(toolTipText)
        addButton.isEnabled = machine.state != .connecting
    }

    private func showWorkspaces() {
        foldButton.image = .icon(symbol: isFolded ? "chevron.right" : "chevron.down", size: 11)
        rows.isHidden = isFolded
        workspaces.show(isFolded ? [] : Self.items(machine))
        tabs.isHidden = isFolded || machine.state != .connected
        tabs.show(machine.tabs)
    }

    /// The machine in full, as classic's tooltip told it: what it does, uses, is, and costs.
    var toolTipText: String {
        [machine.name, ClassicCloudStrings.state(machine.state), machine.gauges.map { "\($0.title) \($0.value)" }.joined(separator: " · "),
         machine.details.facts(id: machine.id), machine.details.image ?? "", machine.usage ?? ClassicCloudStrings.usageUnavailable].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static let newWorkspace = "new-workspace", state = "state", newTerminal = "new-terminal", close = "close"

    /// The rows under a machine's name: New Workspace and its workspaces, or the line that says why there are none yet.
    static func items(_ machine: Machine) -> [ClassicCloudRowList.Item] {
        let indent = ClassicCloudDetailsView.indent
        guard machine.state == .connected else {
            let waits = machine.state == .connecting || machine.state == .starting
            let text = machine.state == .paused ? ClassicCloudStrings.asleep : ClassicCloudStrings.state(machine.state)
            return [.init(id: state, title: text, indent: indent, identifier: "cmux.classicCloud.state.\(machine.id)", isPressable: !waits, isQuiet: true)]
        }
        var items: [ClassicCloudRowList.Item] = [.init(id: newWorkspace, title: ClassicCloudStrings.newWorkspace, icon: "plus", indent: indent,
                                                       identifier: "cmux.classicCloud.\(newWorkspace).\(machine.id)", isQuiet: true)]
        for workspace in machine.workspaces {
            items.append(.init(id: "workspace:" + workspace.id, title: workspace.name, icon: "folder.fill", indent: indent,
                               identifier: "cmux.classicCloud.workspace.\(workspace.id)", isOpen: workspace.tabs.isEmpty ? nil : workspace.isOpen, isCurrent: workspace.isCurrent,
                               buttons: [.init(id: newTerminal, label: ClassicCloudStrings.newTerminalHere, symbol: "plus"),
                                         .init(id: close, label: ClassicCloudStrings.closeWorkspace, symbol: "xmark")]))
            guard workspace.isOpen else { continue }
            items += workspace.tabs.map {
                .init(id: "tab:" + $0.id, title: $0.name, icon: $0.isBrowser ? "globe" : "terminal", indent: indent + ClassicCloudRowList.levelStep,
                      identifier: "cmux.classicCloud.tabRow.\($0.id)", isCurrent: workspace.currentTab == $0.id, buttons: [.init(id: close, label: ClassicCloudStrings.closeTab, symbol: "xmark")],
                      isDraggable: workspace.isCurrent && !$0.isWindowOwn)
            }
        }
        if machine.workspaces.isEmpty { items.append(.init(id: "line", title: ClassicCloudStrings.noWorkspaces, indent: indent, isPressable: false, isQuiet: true)) }
        return items
    }

    /// The workspace or tab a row of ``items(_:)`` stands for.
    private static func target(_ id: String) -> Target? {
        if id.hasPrefix("workspace:") { return .workspace(String(id.dropFirst("workspace:".count))) }
        if id.hasPrefix("tab:") { return .tab(String(id.dropFirst("tab:".count))) }
        return nil
    }

    private func pressButton(_ button: String, on row: String) {
        switch (Self.target(row), button) {
        case (.workspace(let id)?, Self.newTerminal): send(.newTerminalIn(id))
        case (.workspace(let id)?, _): send(.perform("closeWorkspace", .workspace(id)))
        case (.tab(let id)?, _): send(.perform("closeTab", .tab(id)))
        case (nil, _): break
        }
    }

    private func rowMenu(_ id: String) -> NSMenu? {
        switch Self.target(id) {
        case .workspace(let id): workspaceMenu(id)
        case .tab(let id): tabMenu(id)
        case nil: contextMenu()
        }
    }

    private func pressRow(_ id: String) {
        switch Self.target(id) {
        case .workspace(let workspace): send(.show(workspace))
        case .tab(let tab): send(.showTab(tab))
        case nil: send(id == Self.newWorkspace ? .newWorkspace : .open)
        }
    }

    private func pressDetail(_ id: String) {
        switch machine.tabs.open {
        case .ports: send(Int(id).map { .openPort($0) } ?? .refreshTabs)
        case .terminals: send(id == ClassicCloudDetailsView.newTerminal ? .newTerminal : .showTab(id))
        case .displays: send(Int(id).map { .display($0) } ?? .newDisplay)
        case .resources, nil: break
        }
    }

    private func detailMenu(_ id: String) -> NSMenu? {
        switch machine.tabs.open {
        case .ports: Int(id).map(portMenu)
        case .terminals: id == ClassicCloudDetailsView.newTerminal ? tabsMenu() : tabMenu(id)
        case .displays: Int(id).map(displayMenu) ?? tabsMenu()
        case .resources, nil: tabsMenu()
        }
    }

    /// Colors and fonts in this view's theme; the pane calls it when either changes.
    func applyColors() {
        performWithTheme {
            nameLabel.font = Typography.bodyEmphasized
            nameLabel.textColor = Palette.textPrimary
            foldButton.contentTintColor = Palette.textTertiary
        }
        workspaces.applyColors()
        tabs.applyColors()
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    @objc private func addPressed() { send(.newWorkspace) }

    func send(_ action: Action) { act(action, machine.id) }
}
