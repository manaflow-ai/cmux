import AppKit
import CmuxNextDaemonService
import CmuxNextDesign

/// New Machine, as classic cmux asked it: a name, the base image or a machine to fork, the size, what it may reach and
/// whether its coding agents stay up to date, with the plan's use below.
final class ClassicCloudMachineSheet: ClassicCloudCard, NSTextFieldDelegate {
    /// What the sheet asks for while it shows.
    struct Actions {
        /// The newest limits, machines and network catalog.
        var load: @MainActor () async -> (limits: ClassicCloudLimits?, machines: [ClassicCloudCreateRequest.Source], catalog: ClassicCloudNetworkCatalog?)
        /// Edits the allowlist in its own dialog; nil when it was cancelled.
        var editNetwork: @MainActor (ClassicCloudNetworkPolicy, ClassicCloudNetworkCatalog) async -> ClassicCloudNetworkPolicy?
        /// Opens a page that says more.
        var openPage: @MainActor (URL) -> Void
        /// Opens the plans.
        var upgrade: @MainActor () -> Void
    }

    private(set) var form: ClassicCloudMachineForm
    private let actions: Actions
    private let nameField = ClassicCloudCard.field(ClassicCloudStrings.optional, label: ClassicCloudStrings.name, identifier: "cmux.classicCloud.new.name")
    private lazy var basePopup = Self.popup(ClassicCloudStrings.base, identifier: "cmux.classicCloud.new.base", target: self, action: #selector(pickBase))
    private lazy var sizePopup = Self.popup(ClassicCloudStrings.memory, identifier: "cmux.classicCloud.new.size", target: self, action: #selector(pickSize))
    private lazy var networkPopup = Self.popup(ClassicCloudStrings.network, identifier: "cmux.classicCloud.new.network", target: self, action: #selector(pickNetwork))
    private lazy var networkEdge = networkPopup.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -stack.edgeInsets.right)
    private lazy var editButton = CmuxDialogButtonView(CmuxDialogButton(id: "editNetwork", title: ClassicCloudStrings.editAllowlist, role: .normal), hint: nil, target: self, action: #selector(editNetwork))
    private lazy var agentsBox = ThemedCheckbox(checkboxWithTitle: ClassicCloudStrings.keepUpdatedShort, target: self, action: #selector(toggleAgents))
    private let noteLabel = ClassicCloudCard.label("", font: Typography.caption, ink: .secondary, lines: 2)
    private let meterLabel = ClassicCloudCard.label("", font: Typography.caption, ink: .secondary)
    private lazy var upgradeButton = CmuxDialogButtonView(CmuxDialogButton(id: "upgrade", title: ClassicCloudStrings.upgrade, role: .normal), hint: nil, target: self, action: #selector(upgradePressed))
    private var loading: Task<Void, Never>?

    init(form: ClassicCloudMachineForm, actions: Actions) {
        (self.form, self.actions) = (form, actions)
        super.init(title: ClassicCloudStrings.newMachine, identifier: ClassicCloudController.newMachineDialog, cardWidth: 440)
        stack.spacing = 12 * Typography.userScale
        nameField.stringValue = form.name
        nameField.delegate = self
        agentsBox.identifier = NSUserInterfaceItemIdentifier("cmux.classicCloud.new.agents")
        agentsBox.themedToolTip = ClassicCloudStrings.keepUpdated
        for mode in ClassicCloudNetworkPolicy.Mode.allCases {
            networkPopup.addItem(withTitle: ClassicCloudStrings.networkMode(mode))
            networkPopup.lastItem?.representedObject = mode.rawValue
            networkPopup.lastItem?.toolTip = ClassicCloudStrings.networkModeDetail(mode)
        }
        let nameBox = Self.box(nameField)
        addRow(ClassicCloudStrings.name, [nameBox], fills: true)
        for popup in [basePopup, sizePopup, networkPopup] {
            popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
            popup.heightAnchor.constraint(equalToConstant: 24 * Typography.userScale).isActive = true
        }
        addRow(ClassicCloudStrings.base, [basePopup], fills: true)
        addRow(ClassicCloudStrings.memory, [sizePopup], fills: true)
        addRow(ClassicCloudStrings.network, [networkPopup, editButton], fills: true, help: info(ClassicCloudStrings.isolation, ClassicCloudStrings.isolationHelp, page: "https://cmux.com/docs/cloud-security", open: actions.openPage))
        addRow(ClassicCloudStrings.agents, [agentsBox], help: info(ClassicCloudStrings.agentUpdates, ClassicCloudStrings.agentUpdatesHelp, page: "https://cmux.com/docs/cloud/machines#agent-updates", open: actions.openPage))
        for control in [nameBox, basePopup, sizePopup] as [NSView] {
            control.trailingAnchor.constraint(equalTo: stack.trailingAnchor, constant: -stack.edgeInsets.right).isActive = true
        }
        editButton.isHidden = true
        networkEdge.isActive = true
        // Two lines of room always, so a warning moves nothing.
        noteLabel.heightAnchor.constraint(equalToConstant: ceil(NSLayoutManager().defaultLineHeight(for: Typography.caption)) * 2).isActive = true
        add(noteLabel)
        finish(accept: CloudStrings.createConfirmButton, leading: [meterLabel, upgradeButton])
        show()
    }

    override var firstField: NSView? { nameField }
    override func accepts() -> Bool { form.canCreate }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            loading?.cancel()
            return loading = nil
        }
        guard loading == nil else { return }
        // task-owner: this sheet; one read of the plan, bounded by its calls' deadlines.
        loading = Task { [weak self, actions] in
            let (limits, machines, catalog) = await actions.load()
            guard let self, !Task.isCancelled else { return }
            form.update(limits: limits, machines: machines)
            form.catalog = catalog.map { .loaded($0) } ?? .failed
            show()
        }
    }

    // MARK: Drawing the form

    private func show() {
        fill(basePopup, [(ClassicCloudStrings.defaultImage, "", true)] + form.machines.map { ($0.name, $0.id, true) }, selected: form.source?.id ?? "")
        let sizes = form.sizes.map { (form.title(memoryMb: $0), String($0), true) }
        let locked = form.lockedSizes.map { (form.title(memoryMb: $0), String($0), form.limits.upgradePlan(memoryMb: $0) != nil) }
        fill(sizePopup, sizes.isEmpty ? [(ClassicCloudStrings.defaultSize, "", true)] + locked : sizes + locked, selected: form.memoryMb.map { String($0) } ?? "")
        let isLoaded = if case .loaded = form.catalog { true } else { false }
        networkPopup.selectItem(at: ClassicCloudNetworkPolicy.Mode.allCases.firstIndex(of: form.network.mode) ?? 0)
        sizePopup.isEnabled = !form.isFork
        networkPopup.isEnabled = !form.isFork && isLoaded
        editButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        editButton.title = ClassicCloudStrings.allowlistSummary(form.network)
        let hideEditor = form.isFork || !isLoaded || form.network.mode != .allowlist
        if !hideEditor { networkEdge.isActive = false }
        editButton.isHidden = hideEditor
        if hideEditor { networkEdge.isActive = true }
        agentsBox.isEnabled = !form.isFork
        agentsBox.state = form.keepsAgentsUpdated ? .on : .off
        let note = form.note
        noteLabel.stringValue = note?.text ?? ""
        noteLabel.ink = note?.warns == true ? .danger : .secondary
        meterLabel.stringValue = form.limits.machineMeterText ?? ""
        upgradeButton.isHidden = form.upgradePlan == nil
        acceptButton?.isEnabled = form.canCreate
    }

    private func fill(_ popup: ThemedPopUpButton, _ items: [(title: String, value: String, isEnabled: Bool)], selected: String) {
        popup.removeAllItems()
        for item in items {
            popup.menu?.addItem(withTitle: item.title, action: nil, keyEquivalent: "")
            popup.lastItem?.representedObject = item.value
            popup.lastItem?.isEnabled = item.isEnabled
        }
        popup.selectItem(at: items.firstIndex { $0.value == selected } ?? 0)
    }

    // MARK: Edits

    func controlTextDidChange(_ notification: Notification) { form.name = nameField.stringValue }

    @objc private func pickBase() {
        let id = basePopup.selectedItem?.representedObject as? String
        form.source = form.machines.first { $0.id == id }
        show()
    }

    @objc private func pickSize() {
        let size = (sizePopup.selectedItem?.representedObject as? String).flatMap(Int.init)
        // A size of a larger plan offers that plan, and the choice stays as it was.
        if let size, !form.pick(memoryMb: size) { actions.upgrade() }
        show()
    }

    @objc private func pickNetwork() {
        guard let mode = (networkPopup.selectedItem?.representedObject as? String).flatMap(ClassicCloudNetworkPolicy.Mode.init(rawValue:)) else { return }
        let isNewList = mode == .allowlist && form.network.domains.isEmpty && form.network.ranges.isEmpty && form.network.presets.isEmpty
        form.network.mode = mode
        show()
        if isNewList { editNetwork() }
    }

    @objc private func editNetwork() {
        guard case .loaded(let catalog) = form.catalog else { return }
        // task-owner: one press; the dialog it waits for ends with the window.
        Task {
            guard let edited = await actions.editNetwork(form.network, catalog) else { return }
            form.network = edited
            show()
        }
    }

    @objc private func toggleAgents() {
        form.keepsAgentsUpdated = agentsBox.state == .on
        show()
    }

    @objc private func upgradePressed() { actions.upgrade() }
}
