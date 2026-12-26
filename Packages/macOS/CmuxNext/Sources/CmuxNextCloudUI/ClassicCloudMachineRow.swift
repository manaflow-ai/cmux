import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// One machine of the Cloud v1 pane: its state and name (a click wakes, connects and opens it), its workspaces, and its
/// menu (the ⋮ button and a right-click).
final class ClassicCloudMachineRow: NSView {
    /// What the row shows, read above the list.
    nonisolated struct Machine: Identifiable, Equatable, Sendable {
        nonisolated struct Workspace: Identifiable, Equatable, Sendable { let id, name: String }
        let id, name: String
        let state: ClassicCloudMachineSession.State
        let workspaces: [Workspace]
        var details = ClassicCloudMachineDetails()
        var limits = ClassicCloudLimits()
        var isPinned = false
        /// Whether it may move up and down the list.
        var moves = (up: false, down: false)
        var tabs = ClassicCloudDetailsView.Content()

        static func == (a: Self, b: Self) -> Bool {
            a.id == b.id && a.name == b.name && a.state == b.state && a.workspaces == b.workspaces && a.details == b.details
                && a.limits == b.limits && a.isPinned == b.isPinned && a.moves == b.moves && a.tabs == b.tabs
        }
    }

    enum Action: Equatable {
        case fold, open, newWorkspace, show(String), showTab(String), tab(ClassicCloudDetailsView.Tab)
        case pause, restart, rename, delete, refresh, status, checkpoint, fork
        case pin(Bool), move(Int), resize(ClassicCloudResize), network, keepAgentsUpdated(Bool)
        case desktop, fullClient, openPort(Int), copyPortLink(Int), copy(String)
    }

    /// The rows under a machine whose menu is the app's own.
    enum Target: Equatable { case workspace(String), tab(String) }

    private(set) var machine: Machine
    private var isFolded = false
    private let act: (Action, String) -> Void
    private let dot = NSView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let stateLabel = NSTextField(labelWithString: "")
    private lazy var foldButton = ClassicCloudPressButton(label: machine.name)
    private lazy var openButton = ClassicCloudPressButton(label: machine.name)
    private let moreButton = OverflowButton(label: ClassicCloudStrings.more)
    private let rows = NSStackView()
    private let workspaces = ClassicCloudRowList()
    private let tabs = ClassicCloudDetailsView()
    /// The app's menu for a workspace or a terminal.
    var menuFor: ((Target) -> NSMenu?)?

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
        openButton.onPress = { [weak self] in self?.send(.open) }
        openButton.setAccessibilityIdentifier("cmux.classicCloud.machine.\(machine.id)")
        moreButton.setAccessibilityIdentifier("cmux.classicCloud.more.\(machine.id)")
        moreButton.pressMenu = { [weak self] in self?.contextMenu() }

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        for label in [nameLabel, stateLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
        }
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        stateLabel.setContentHuggingPriority(.required, for: .horizontal)
        for view in [dot, nameLabel, stateLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            openButton.addSubview(view)
        }

        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0
        for view in [workspaces, tabs] {
            rows.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        workspaces.onPress = { [weak self] in self?.send(.show($0)) }
        workspaces.menuFor = { [weak self] in self?.menuFor?(.workspace($0)) }
        tabs.onTab = { [weak self] in self?.send(.tab($0)) }
        tabs.list.onPress = { [weak self] in self?.pressDetail($0) }
        tabs.list.menuFor = { [weak self] in self?.detailMenu($0) }
        moreButton.translatesAutoresizingMaskIntoConstraints = false
        rows.translatesAutoresizingMaskIntoConstraints = false
        for view in [foldButton, openButton, moreButton, rows] { addSubview(view) }
        NSLayoutConstraint.activate([
            foldButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space2),
            foldButton.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            foldButton.widthAnchor.constraint(equalToConstant: 18), foldButton.heightAnchor.constraint(equalToConstant: 24),
            openButton.leadingAnchor.constraint(equalTo: foldButton.trailingAnchor),
            openButton.topAnchor.constraint(equalTo: topAnchor),
            openButton.heightAnchor.constraint(equalToConstant: 30),
            moreButton.leadingAnchor.constraint(equalTo: openButton.trailingAnchor, constant: Metrics.space1),
            moreButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space2),
            moreButton.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            moreButton.widthAnchor.constraint(equalToConstant: 24), moreButton.heightAnchor.constraint(equalToConstant: 24),
            dot.leadingAnchor.constraint(equalTo: openButton.leadingAnchor, constant: Metrics.space2),
            dot.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7), dot.heightAnchor.constraint(equalToConstant: 7),
            nameLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: Metrics.space3),
            nameLabel.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            stateLabel.leadingAnchor.constraint(greaterThanOrEqualTo: nameLabel.trailingAnchor, constant: Metrics.space2),
            stateLabel.trailingAnchor.constraint(equalTo: openButton.trailingAnchor, constant: -Metrics.space2),
            stateLabel.centerYAnchor.constraint(equalTo: openButton.centerYAnchor),
            rows.topAnchor.constraint(equalTo: openButton.bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: openButton.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: moreButton.trailingAnchor),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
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
        stateLabel.stringValue = ClassicCloudStrings.state(machine.state)
        foldButton.setAccessibilityLabel(machine.name)
        openButton.setAccessibilityLabel("\(machine.name), \(stateLabel.stringValue)")
        openButton.isEnabled = machine.state != .connecting
    }

    private func showWorkspaces() {
        let isConnected = machine.state == .connected
        foldButton.isHidden = !isConnected
        foldButton.image = .icon(symbol: isFolded ? "chevron.right" : "chevron.down", size: 11)
        // Under the machine's name: past the dot and its gaps.
        workspaces.show(isFolded ? [] : machine.workspaces.map {
            .init(id: $0.id, title: $0.name, indent: ClassicCloudDetailsView.indent, identifier: "cmux.classicCloud.workspace.\($0.id)")
        })
        tabs.isHidden = isFolded || !isConnected
        tabs.show(machine.tabs)
    }

    private func pressDetail(_ id: String) {
        switch machine.tabs.open {
        case .ports: if let port = Int(id) { send(.openPort(port)) }
        case .terminals: send(.showTab(id))
        case .resources, nil: break
        }
    }

    private func detailMenu(_ id: String) -> NSMenu? {
        switch machine.tabs.open {
        case .ports: Int(id).map(portMenu)
        case .terminals: menuFor?(.tab(id))
        case .resources, nil: nil
        }
    }

    /// Colors and fonts in this view's theme; the pane calls it when either changes.
    func applyColors() {
        performWithTheme {
            nameLabel.font = Typography.bodyEmphasized
            nameLabel.textColor = Palette.textPrimary
            stateLabel.font = Typography.caption
            stateLabel.textColor = Palette.textTertiary
            foldButton.contentTintColor = Palette.textTertiary
            dot.layer?.backgroundColor = dotColor.cgColor
        }
        workspaces.applyColors()
        tabs.applyColors()
    }

    private var dotColor: NSColor {
        switch machine.state {
        case .connected, .ready: Palette.success
        case .connecting, .starting: Palette.attention
        case .failed, .unreachable: Palette.danger
        case .paused: Palette.textTertiary
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    func send(_ action: Action) { act(action, machine.id) }
}
