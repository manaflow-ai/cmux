public import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// The Cloud v1 pane: a paid Classic account's machines and what they hold, as classic cmux's right sidebar showed them: the
/// team and Invite, New Cloud Machine, and the Cloud Machines list. It lives in the right dock (⌥⌘B); the sidebar's cloud
/// button opens it there.
public final class ClassicCloudPaneView: NSView {
    private let controller: ClassicCloudController
    private(set) var content = Content(load: .loading)
    private var isSectionFolded = false
    private var folded: Set<String> = []
    private var rows: [String: ClassicCloudMachineRow] = [:]
    private var createRows: [String: ClassicCloudCreateRow] = [:]
    private let tabs = Tabs()
    private var watch: Task<Void, Never>?

    private let header = ClassicCloudHeaderView()
    private let separator = NSView()
    private let newButton = ClassicCloudNewMachineButton()
    private let notice = ClassicCloudNoticeBar()
    private let section = ClassicCloudSectionHeader()
    private let column = ClassicCloudMachineColumn()
    private let scroll = NSScrollView()
    private let placeholder = ClassicCloudPlaceholderView()
    private lazy var newGone = newButton.heightAnchor.constraint(equalToConstant: 0)

    public init(controller: ClassicCloudController) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityIdentifier("cmux.classicCloud.pane")
        build()
        render(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func build() {
        let host = controller.host
        header.teamMenu = { [controller] in host.teamMenu({ Task { await controller.invite() } }, { Task { await controller.createTeam() } }) } // task-owner: one click's dialog, ends with the window
        header.onInvite = { [weak self, controller] in self?.run { await controller.invite() } }
        newButton.shortcut = { host.shortcut("newCloudMachine") }
        newButton.showsHints = { DesignSettings.shared.showModifierHoldHints }
        newButton.onPress = { [weak self] in self?.newMachine() }
        newButton.clipsToBounds = true
        section.onNew = { [weak self] in self?.newMachine() }
        section.onRefresh = { [weak self] in self?.refresh() }
        notice.onRefresh = { [weak self] in self?.refresh() }
        section.onFold = { [weak self] in
            guard let self else { return }
            isSectionFolded.toggle()
            render(content)
        }
        placeholder.onPress = { [weak self] in self?.placeholderPressed() }
        column.onPlace = { [weak self] id, index in self?.act(.place(index), id) }
        separator.wantsLayer = true

        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.edgeInsets = NSEdgeInsets(top: Metrics.space1, left: 0, bottom: Metrics.space2, right: 0)
        column.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = column
        place(section, at: 0)

        for view in [header, separator, newButton, notice, scroll, placeholder] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            newButton.topAnchor.constraint(equalTo: separator.bottomAnchor),
            notice.topAnchor.constraint(equalTo: newButton.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: notice.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            placeholder.topAnchor.constraint(equalTo: notice.bottomAnchor),
            placeholder.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            column.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            column.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
    }

    // MARK: Content

    private func follow() {
        watch?.cancel()
        watch = nil
        guard window != nil else { return }
        let controller = controller, tabs = tabs
        let (first, later) = ObservationStream.current { Self.content(of: controller, tabs: tabs) }
        render(first)
        // task-owner: this pane, cancelled when it leaves its window.
        watch = Task { [weak self] in
            for await content in later {
                guard let self, !Task.isCancelled else { return }
                render(content)
            }
        }
    }

    func render(_ next: Content) {
        content = next
        header.show(next.team)
        newButton.isHidden = !next.isEntitled
        newGone.isActive = !next.isEntitled
        newButton.isEnabled = next.isEntitled && !next.team.isSwitching
        let instead = next.placeholder
        placeholder.show(instead)
        scroll.isHidden = instead != nil
        notice.show(next.notice)
        section.show(count: next.count, usage: next.usage, isFolded: isSectionFolded, isLoading: next.load == .loading)

        let shows = instead == nil && !isSectionFolded
        let listed = shows ? next.machines : [], creates = shows ? next.creates : []
        let listedIDs = Set(listed.map(\.id)), createIDs = Set(creates.map(\.id))
        for (id, row) in rows where !listedIDs.contains(id) {
            row.removeFromSuperview()
            rows[id] = nil
        }
        for (id, row) in createRows where !createIDs.contains(id) {
            row.removeFromSuperview()
            createRows[id] = nil
        }
        for (index, create) in creates.enumerated() {
            let row = createRows[create.id] ?? ClassicCloudCreateRow(create: create) { [controller] action, id in
                Task { await controller.run(action, onCreate: id) } // task-owner: one click, bounded by Classic's own deadlines
            }
            createRows[create.id] = row
            place(row, at: 1 + index)
            row.update(create)
        }
        for (index, machine) in listed.enumerated() {
            let row = rows[machine.id] ?? makeRow(machine)
            place(row, at: 1 + creates.count + index)
            row.update(machine, isFolded: folded.contains(machine.id))
            // A machine that just connected says what it serves without being asked.
            if machine.state == .connected, machine.tabs.portsPhase == .idle { read(.ports, of: machine.id) }
            // A running machine lists its workspaces without being opened first; a paused one stays asleep.
            if machine.state == .ready, let session = controller.inventory.sessions[key: machine.id] { run { await session.connectIfRunning() } }
        }
        applyColors()
    }

    private func place(_ row: NSView, at index: Int) {
        guard !column.arrangedSubviews.indices.contains(index) || column.arrangedSubviews[index] !== row else { return }
        column.insertArrangedSubview(row, at: index)
        row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
    }

    private func makeRow(_ machine: ClassicCloudMachineRow.Machine) -> ClassicCloudMachineRow {
        let row = ClassicCloudMachineRow(machine: machine) { [weak self] in self?.act($0, $1) }
        rows[machine.id] = row
        return row
    }

    // MARK: Actions

    /// Reads the list again, and what the open tabs show.
    private func refresh() {
        for session in controller.inventory.sessions { session.forgetFailure() }
        controller.inventory.reload()
        for machine in content.machines where machine.state == .connected {
            for tab in Set<ClassicCloudDetailsView.Tab>([.ports, tabs.open[machine.id] ?? .ports]) { read(tab, of: machine.id) }
        }
    }

    private func newMachine() { run { [controller] in await controller.newMachineReporting() } }

    private func placeholderPressed() {
        if !content.isEntitled { controller.openPlans() } else if case .failed = content.load { refresh() } else { newMachine() }
    }

    private func act(_ action: ClassicCloudMachineRow.Action, _ id: String) {
        switch action {
        case .fold:
            if folded.remove(id) == nil { folded.insert(id) }
            render(content)
        case .toggle(let workspace):
            if tabs.workspaces.remove(workspace) == nil { tabs.workspaces.insert(workspace) }
        case .tab(let tab):
            tabs.open[id] = tabs.open[id] == tab ? nil : tab
            if tabs.open[id] == tab { read(tab, of: id) }
        case .refreshTabs:
            for tab in Set<ClassicCloudDetailsView.Tab>([.ports, tabs.open[id] ?? .ports]) { read(tab, of: id) }
        default: run { [controller] in await controller.run(action, on: id) }
        }
    }

    /// Reads what `tab` shows again; the terminals are the machine's own live list.
    private func read(_ tab: ClassicCloudDetailsView.Tab, of id: String) {
        guard let inspection = controller.inventory.sessions[key: id]?.inspection else { return }
        switch tab {
        case .ports: run { await inspection.readPorts() }
        case .displays: run { await inspection.readDisplays() }
        case .resources: run { await inspection.readStats() }
        case .terminals: break
        }
    }

    /// One click's work; its failure is a toast.
    private func run(_ work: @escaping @MainActor () async -> Void) { Task { await work() } } // task-owner: one click, bounded by Classic's own deadlines

    // MARK: Window and theme

    /// Showing the pane reads the list again, so a machine made or paused elsewhere is there.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        follow()
        if window != nil { controller.inventory.reload() }
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// A theme change does not reach a hidden view, so the colors are read again when it shows.
    public override func viewDidUnhide() {
        super.viewDidUnhide()
        applyColors()
    }

    private func applyColors() {
        performWithTheme {
            layer?.backgroundColor = Palette.contentBackground.cgColor
            separator.layer?.backgroundColor = Palette.separator.cgColor
        }
        header.applyColors()
        newButton.applyColors()
        notice.applyColors()
        section.applyColors()
        placeholder.applyColors()
        for row in rows.values { row.applyColors() }
        for row in createRows.values { row.applyColors() }
    }
}
