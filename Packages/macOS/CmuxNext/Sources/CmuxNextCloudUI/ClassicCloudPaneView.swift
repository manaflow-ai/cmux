public import AppKit
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextIcons
import Observation

/// The Cloud v1 pane: a paid Classic account's machines and their workspaces, as classic cmux's right sidebar listed them.
/// It lives in the right dock (⌥⌘B); the sidebar's cloud button opens it there.
public final class ClassicCloudPaneView: NSView {
    /// What the pane shows, read from the account's machines.
    nonisolated struct Content: Equatable, Sendable {
        nonisolated enum Load: Equatable, Sendable { case loading, loaded, failed(String) }
        var isEntitled = true
        var load = Load.loaded
        var machines: [ClassicCloudMachineRow.Machine] = []
        var creates: [ClassicCloudCreateRow.Create] = []
        /// The plan's machines and shared pool, at the foot of the pane.
        var usage = ""
    }

    /// The list's column: rows start at the top.
    private final class Column: NSStackView { override var isFlipped: Bool { true } }

    private let controller: ClassicCloudController
    private(set) var content = Content(load: .loading)
    private var folded: Set<String> = []
    private var rows: [String: ClassicCloudMachineRow] = [:]
    private var createRows: [String: ClassicCloudCreateRow] = [:]
    /// The open tab under each machine.
    private let tabs = Tabs()

    @Observable fileprivate final class Tabs { var open: [String: ClassicCloudDetailsView.Tab] = [:] }
    private var watch: Task<Void, Never>?

    private let titleLabel = NSTextField(labelWithString: ClassicCloudStrings.title)
    private let headerSpinner = StatusIndicatorView.spinner()
    private let refreshButton = ClassicCloudPressButton(label: ClassicCloudStrings.refresh, image: .icon(symbol: "arrow.clockwise", size: 14))
    private let newButton = PlusButton(label: ClassicCloudStrings.newMachine)
    private let separator = NSView()
    private let noticeSpinner = StatusIndicatorView.spinner()
    private let noticeLabel = NSTextField(wrappingLabelWithString: "")
    private let noticeButton = ThemedBezelButton(frame: .zero)
    private lazy var notice = NSStackView(views: [noticeSpinner, noticeLabel, noticeButton])
    private let column = Column()
    private let scroll = NSScrollView()
    private let usageLabel = NSTextField(labelWithString: "")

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
        refreshButton.themedToolTip = ClassicCloudStrings.refresh
        refreshButton.onPress = { [weak self] in self?.refresh() }
        newButton.setAccessibilityIdentifier("cmux.classicCloud.new")
        for button in [newButton, noticeButton] { button.target = self }
        newButton.action = #selector(newMachine)
        noticeButton.action = #selector(noticePressed)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let header = NSStackView(views: [titleLabel, headerSpinner, spacer, refreshButton, newButton])
        header.spacing = Metrics.space3
        header.alignment = .centerY
        header.edgeInsets = NSEdgeInsets(top: Metrics.space2, left: Metrics.space5, bottom: Metrics.space2, right: Metrics.space3)
        separator.wantsLayer = true

        notice.orientation = .vertical
        notice.alignment = .centerX
        notice.spacing = Metrics.space4
        notice.edgeInsets = NSEdgeInsets(top: Metrics.space6, left: Metrics.space5, bottom: Metrics.space5, right: Metrics.space5)
        noticeLabel.alignment = .center
        noticeLabel.isSelectable = true // a failure can be copied
        noticeLabel.focusRingType = .none
        noticeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.edgeInsets = NSEdgeInsets(top: Metrics.space2, left: 0, bottom: Metrics.space2, right: 0)
        column.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = column

        usageLabel.lineBreakMode = .byTruncatingTail
        usageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        usageLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(usageLabel)

        for view in [header, separator, notice, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
            view.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        }
        noticeGone = notice.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.heightAnchor.constraint(equalToConstant: 38),
            headerSpinner.widthAnchor.constraint(equalToConstant: 12), headerSpinner.heightAnchor.constraint(equalToConstant: 12),
            refreshButton.widthAnchor.constraint(equalToConstant: 24), refreshButton.heightAnchor.constraint(equalToConstant: 24),
            separator.topAnchor.constraint(equalTo: header.bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            notice.topAnchor.constraint(equalTo: separator.bottomAnchor),
            noticeSpinner.widthAnchor.constraint(equalToConstant: 16), noticeSpinner.heightAnchor.constraint(equalToConstant: 16),
            scroll.topAnchor.constraint(equalTo: notice.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: usageLabel.topAnchor, constant: -Metrics.space2),
            usageLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space5),
            usageLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.space5),
            usageLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Metrics.space3),
            column.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            column.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            column.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
    }

    /// Holds the notice at no height while there is nothing to say, so the list starts under the header.
    private var noticeGone: NSLayoutConstraint?

    // MARK: Content

    private static func content(of controller: ClassicCloudController, tabs: Tabs) -> Content {
        let inventory = controller.inventory
        let load: Content.Load = switch inventory.load {
        case .idle, .loading: .loading
        case .loaded: .loaded
        case .failed(let error): .failed(controller.host.errorText(error))
        }
        let shown = inventory.sessions.map(\.machineID), limits = inventory.limits ?? .init(), order = inventory.order
        let machines = inventory.sessions.map { session in
            var machine = machine(session, tab: tabs.open[session.machineID], name: controller.host.workspaceName)
            machine.limits = limits
            machine.isPinned = order.pinned.contains(machine.id)
            machine.moves = (order.canMove(machine.id, by: -1, in: shown), order.canMove(machine.id, by: 1, in: shown))
            return machine
        }
        return Content(isEntitled: inventory.isClassicEntitled, load: load, machines: machines,
                       creates: inventory.creates.map { .init(id: $0.id, name: $0.request.title, failure: $0.failure) },
                       usage: [limits.machinesText, limits.poolText].compactMap(\.self).joined(separator: " · "))
    }

    private static func machine(_ session: ClassicCloudMachineSession, tab: ClassicCloudDetailsView.Tab?, name: (WorkspaceModel) -> String) -> ClassicCloudMachineRow.Machine {
        let state = session.state, workspaces = state == .connected ? ClassicCloudController.workspaces(of: session) : []
        var machine = ClassicCloudMachineRow.Machine(id: session.machineID, name: session.name, state: state, workspaces: workspaces.map { .init(id: $0.id, name: name($0)) })
        machine.details = session.details
        guard state == .connected else { return machine }
        let inspection = session.inspection
        machine.tabs = .init(open: tab, ports: inspection.ports, portsPhase: inspection.portsPhase, terminals: workspaces.flatMap { workspace in
            workspace.screens.flatMap(\.panes).flatMap(\.tabs).filter { $0.kind == .pty }.map {
                .init(id: $0.id, name: $0.displayTitle.isEmpty ? ClassicCloudStrings.terminal : $0.displayTitle, workspace: name(workspace))
            }
        }, gauges: tab == .resources ? ClassicCloudController.gauges(inspection.stats, size: session.details.size) : [], gaugesPhase: inspection.statsPhase)
        return machine
    }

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
        let isLoading = next.load == .loading
        for button in [refreshButton, newButton] { button.isEnabled = next.isEntitled }
        headerSpinner.isHidden = !(next.isEntitled && isLoading && !next.machines.isEmpty)
        headerSpinner.spin(!headerSpinner.isHidden)
        renderNotice()

        let listed = next.isEntitled ? next.machines : []
        for (id, row) in rows where !listed.contains(where: { $0.id == id }) {
            row.removeFromSuperview()
            rows[id] = nil
        }
        let creates = next.isEntitled ? next.creates : []
        for (id, row) in createRows where !creates.contains(where: { $0.id == id }) {
            row.removeFromSuperview()
            createRows[id] = nil
        }
        for (index, create) in creates.enumerated() {
            let row = createRows[create.id] ?? ClassicCloudCreateRow(create: create) { [controller] action, id in
                Task { await controller.run(action, onCreate: id) } // task-owner: one click, bounded by Classic's own deadlines
            }
            createRows[create.id] = row
            place(row, at: index)
            row.update(create)
        }
        for (index, machine) in listed.enumerated() {
            let row = rows[machine.id] ?? makeRow(machine)
            place(row, at: creates.count + index)
            row.update(machine, isFolded: folded.contains(machine.id))
            // A machine that just connected says what it serves without being asked.
            if machine.state == .connected, machine.tabs.portsPhase == .idle { read(.ports, of: machine.id) }
        }
        usageLabel.stringValue = next.isEntitled ? next.usage : ""
        applyColors()
    }

    private func place(_ row: NSView, at index: Int) {
        guard column.arrangedSubviews.firstIndex(of: row) != index else { return }
        column.insertArrangedSubview(row, at: index)
        row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
    }

    private func makeRow(_ machine: ClassicCloudMachineRow.Machine) -> ClassicCloudMachineRow {
        let row = ClassicCloudMachineRow(machine: machine) { [weak self] in self?.act($0, $1) }
        rows[machine.id] = row
        row.menuFor = { [controller, id = machine.id] in
            switch $0 {
            case .workspace(let workspace): controller.host.workspaceMenu(workspace, id)
            case .tab(let tab): controller.host.tabMenu(tab, id)
            }
        }
        return row
    }

    /// The line above the list, or in its place: loading, a failure, no machines, or no plan.
    private func renderNotice() {
        var text = "", button = ""
        if !content.isEntitled {
            text = ClassicCloudStrings.needsPlan
        } else if case .failed(let message) = content.load {
            (text, button) = (message, ClassicCloudStrings.refresh)
        } else if content.load == .loaded, content.machines.isEmpty, content.creates.isEmpty {
            (text, button) = (ClassicCloudStrings.empty, ClassicCloudStrings.newMachine)
        }
        let waits = content.isEntitled && content.load == .loading && content.machines.isEmpty
        noticeLabel.stringValue = text
        noticeLabel.isHidden = text.isEmpty
        noticeButton.title = button
        noticeButton.isHidden = button.isEmpty
        noticeSpinner.isHidden = !waits
        noticeSpinner.spin(waits)
        notice.isHidden = text.isEmpty && !waits
        noticeGone?.isActive = notice.isHidden
    }

    // MARK: Actions

    /// Reads the list again, and what the open tabs show.
    private func refresh() {
        controller.inventory.reload()
        for machine in content.machines where machine.state == .connected {
            for tab in Set([.ports, tabs.open[machine.id] ?? .ports]) { read(tab, of: machine.id) }
        }
    }

    @objc private func newMachine() { run { [controller] in await controller.newMachineReporting() } }

    @objc private func noticePressed() {
        if case .failed = content.load { controller.inventory.reload() } else { newMachine() }
    }

    private func act(_ action: ClassicCloudMachineRow.Action, _ id: String) {
        switch action {
        case .fold:
            if folded.remove(id) == nil { folded.insert(id) }
            render(content)
        case .tab(let tab):
            tabs.open[id] = tabs.open[id] == tab ? nil : tab
            if tabs.open[id] == tab { read(tab, of: id) }
        default: run { [controller] in await controller.run(action, on: id) }
        }
    }

    /// Reads what `tab` shows again; the terminals are the machine's own live list.
    private func read(_ tab: ClassicCloudDetailsView.Tab, of id: String) {
        guard let inspection = controller.inventory.sessions[key: id]?.inspection else { return }
        switch tab {
        case .ports: run { await inspection.readPorts() }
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
            titleLabel.font = Typography.header
            titleLabel.textColor = Palette.textPrimary
            usageLabel.font = Typography.caption
            usageLabel.textColor = Palette.textTertiary
            refreshButton.contentTintColor = Palette.textSecondary
            noticeLabel.font = Typography.body
            if case .failed = content.load { noticeLabel.textColor = Palette.danger } else { noticeLabel.textColor = Palette.textSecondary }
        }
        for row in rows.values { row.applyColors() }
        for row in createRows.values { row.applyColors() }
    }
}
