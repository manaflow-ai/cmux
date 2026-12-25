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
    }

    enum Action: Equatable { case fold, open, newWorkspace, show(String), pause, rename, delete }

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
    private var workspaceRows: [String: (button: ClassicCloudPressButton, label: NSTextField)] = [:]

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
        let workspacesChanged = next.workspaces != machine.workspaces || isFolded != self.isFolded
        guard next != machine || workspacesChanged else { return }
        (machine, self.isFolded) = (next, isFolded)
        showMachine()
        if workspacesChanged { showWorkspaces() }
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
        foldButton.isHidden = machine.workspaces.isEmpty
        foldButton.image = .icon(symbol: isFolded ? "chevron.right" : "chevron.down", size: 11)
        let shown = isFolded ? [] : machine.workspaces
        for (id, row) in workspaceRows where !shown.contains(where: { $0.id == id }) {
            row.button.removeFromSuperview()
            workspaceRows[id] = nil
        }
        for (index, workspace) in shown.enumerated() {
            let row = workspaceRows[workspace.id] ?? makeWorkspaceRow(workspace.id)
            row.label.stringValue = workspace.name
            row.button.setAccessibilityLabel(workspace.name)
            guard rows.arrangedSubviews.firstIndex(of: row.button) != index else { continue }
            rows.insertArrangedSubview(row.button, at: index)
            row.button.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
    }

    private func makeWorkspaceRow(_ id: String) -> (button: ClassicCloudPressButton, label: NSTextField) {
        let button = ClassicCloudPressButton(label: "")
        button.onPress = { [weak self] in self?.send(.show(id)) }
        button.setAccessibilityIdentifier("cmux.classicCloud.workspace.\(id)")
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        button.addSubview(label)
        NSLayoutConstraint.activate([
            button.heightAnchor.constraint(equalToConstant: 26),
            // Under the machine's name: past the dot and its gaps.
            label.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: Metrics.space2 + 7 + Metrics.space3),
            label.trailingAnchor.constraint(lessThanOrEqualTo: button.trailingAnchor, constant: -Metrics.space2),
            label.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        ])
        workspaceRows[id] = (button, label)
        return (button, label)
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
            for row in workspaceRows.values {
                row.label.font = Typography.body
                row.label.textColor = Palette.textSecondary
            }
        }
    }

    private var dotColor: NSColor {
        switch machine.state {
        case .connected, .ready: Palette.success
        case .connecting, .starting: Palette.attention
        case .failed, .unreachable: Palette.danger
        case .paused: Palette.textTertiary
        }
    }

    // MARK: Menu

    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
        add(ClassicCloudStrings.newWorkspace, #selector(menuNewWorkspace))
        if machine.state == .paused {
            add(ClassicCloudStrings.resume, #selector(menuResume))
        } else {
            add(ClassicCloudStrings.pause, #selector(menuPause))
        }
        add(ClassicCloudStrings.rename, #selector(menuRename))
        menu.addItem(.separator())
        add(ClassicCloudStrings.delete, #selector(menuDelete))
        return menu
    }

    @objc private func menuNewWorkspace() { send(.newWorkspace) }
    @objc private func menuResume() { send(.open) }
    @objc private func menuPause() { send(.pause) }
    @objc private func menuRename() { send(.rename) }
    @objc private func menuDelete() { send(.delete) }

    private func send(_ action: Action) { act(action, machine.id) }
}
