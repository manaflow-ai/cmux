public import AppKit
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextIcons

/// The Cloud v1 pane: a paid Classic account's machines and their workspaces, as classic cmux's right sidebar listed them.
/// It lives in the right dock (⌥⌘B); the sidebar's cloud button opens it there.
public final class ClassicCloudPaneView: NSView {
    /// What the pane shows, read from the account's machines.
    nonisolated struct Content: Equatable, Sendable {
        nonisolated enum Load: Equatable, Sendable { case loading, loaded, failed(String) }
        var isEntitled = true
        var load = Load.loaded
        var machines: [ClassicCloudMachineRow.Machine] = []
    }

    /// The list's column: rows start at the top.
    private final class Column: NSStackView { override var isFlipped: Bool { true } }

    private let controller: ClassicCloudController
    private(set) var content = Content(load: .loading)
    private var folded: Set<String> = []
    private var rows: [String: ClassicCloudMachineRow] = [:]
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
        refreshButton.onPress = { [weak self] in self?.controller.inventory.reload() }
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
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            column.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            column.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
    }

    /// Holds the notice at no height while there is nothing to say, so the list starts under the header.
    private var noticeGone: NSLayoutConstraint?

    // MARK: Content

    private static func content(of controller: ClassicCloudController) -> Content {
        let inventory = controller.inventory
        let load: Content.Load = switch inventory.load {
        case .idle, .loading: .loading
        case .loaded: .loaded
        case .failed(let error): .failed(controller.host.errorText(error))
        }
        return Content(isEntitled: inventory.isClassicEntitled, load: load, machines: inventory.sessions.map { session in
            let state = session.state
            return .init(id: session.machineID, name: session.name, state: state,
                         workspaces: state == .connected ? ClassicCloudController.workspaces(of: session).map { .init(id: $0.id, name: $0.displayName) } : [])
        })
    }

    private func follow() {
        watch?.cancel()
        watch = nil
        guard window != nil else { return }
        let controller = controller
        let (first, later) = ObservationStream.current { Self.content(of: controller) }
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
        for (index, machine) in listed.enumerated() {
            let row = rows[machine.id] ?? makeRow(machine)
            if column.arrangedSubviews.firstIndex(of: row) != index {
                column.insertArrangedSubview(row, at: index)
                row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            }
            row.update(machine, isFolded: folded.contains(machine.id))
        }
        applyColors()
    }

    private func makeRow(_ machine: ClassicCloudMachineRow.Machine) -> ClassicCloudMachineRow {
        let row = ClassicCloudMachineRow(machine: machine) { [weak self] in self?.act($0, $1) }
        rows[machine.id] = row
        return row
    }

    /// The line above the list, or in its place: loading, a failure, no machines, or no plan.
    private func renderNotice() {
        var text = "", button = ""
        if !content.isEntitled {
            text = ClassicCloudStrings.needsPlan
        } else if case .failed(let message) = content.load {
            (text, button) = (message, ClassicCloudStrings.refresh)
        } else if content.load == .loaded, content.machines.isEmpty {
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

    @objc private func newMachine() { run { [controller] in await controller.newMachineReporting() } }

    @objc private func noticePressed() {
        if case .failed = content.load { controller.inventory.reload() } else { newMachine() }
    }

    private func act(_ action: ClassicCloudMachineRow.Action, _ id: String) {
        switch action {
        case .fold:
            if folded.remove(id) == nil { folded.insert(id) }
            render(content)
        case .open: run { [controller] in await controller.openReporting(id) }
        case .newWorkspace: run { [controller] in await controller.openReporting(id, create: true) }
        case .show(let workspace): controller.show(workspace: workspace, on: id)
        case .pause: on(id, controller.pause)
        case .rename: on(id, controller.rename)
        case .delete: on(id, controller.delete)
        }
    }

    private func on(_ id: String, _ work: @escaping @MainActor (ClassicCloudMachineSession) async -> Void) {
        guard let session = controller.inventory.sessions[key: id] else { return }
        run { await work(session) }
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
            refreshButton.contentTintColor = Palette.textSecondary
            noticeLabel.font = Typography.body
            if case .failed = content.load { noticeLabel.textColor = Palette.danger } else { noticeLabel.textColor = Palette.textSecondary }
        }
        for row in rows.values { row.applyColors() }
    }
}
