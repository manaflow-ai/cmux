public import AppKit
import CmuxNextDesign

/// The Diagnostics page (an internal page tab): `cmux doctor --json` drawn live — build, counts,
/// main-thread passes by share, the worst stalls with their first frames, frames by surface, CPU
/// and memory by process, and cache hit rates — with Copy Report and Save Bundle… (Leo, 2026-11-30:
/// "be able to see where our frames and cpu/ram go"). NEXT is a GUI, so the same report the CLI
/// prints is a page too.
///
/// It refreshes only while seen: in a window, not hidden, and the window not occluded. Leaving any
/// of those cancels the model's loop, and a closed tab drops the view and its model.
@MainActor
public final class DiagnosticsPageView: NSView {
    public let model: DiagnosticsPageModel
    private let scroll = NSScrollView()
    private let stack = NSStackView()
    private let status = NSTextField(labelWithString: "")
    private let copyButton = NSButton()
    private let saveButton = NSButton()
    private var occlusion: NSObjectProtocol?
    private var shownState: DiagnosticsPageModel.State?
    /// What the state draws below the buttons: one view, swapped whole on each change.
    private var content: NSView?
    static let stackFrameCount = 4

    public init(model: DiagnosticsPageModel) {
        self.model = model
        super.init(frame: .zero)
        setAccessibilityIdentifier("cmux.diagnostics.page")
        wantsLayer = true

        copyButton.title = DiagnosticsStrings.copyReport
        copyButton.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyReport)
        copyButton.setAccessibilityIdentifier("cmux.diagnostics.copyReport")
        saveButton.title = DiagnosticsStrings.saveBundle
        saveButton.bezelStyle = .rounded
        saveButton.target = self
        saveButton.action = #selector(saveBundle)
        saveButton.setAccessibilityIdentifier("cmux.diagnostics.saveBundle")
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 24, right: 24)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let buttons = NSStackView(views: [copyButton, saveButton, status])
        buttons.spacing = 8
        stack.addArrangedSubview(buttons)
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor), stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor), stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        model.onChange = { [weak self] in self?.render() }
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// A tab's page: its own model, reading the report through `cli` (the bundled `cmux`).
    package static func make(cli: @escaping @MainActor () async -> URL?) -> DiagnosticsPageView {
        DiagnosticsPageView(model: DiagnosticsPageModel(cli: cli))
    }

    nonisolated deinit {
        // An NSView is released on the main thread; the model's timer and run end with the model.
        MainActor.assumeIsolated {
            if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        }
    }

    override public func updateLayer() { layer?.backgroundColor = Palette.windowBackground.cgColor }

    // MARK: Seen or not

    /// Whether the page is on screen now: polls run only while this holds.
    var isSeen: Bool {
        guard let window, !isHiddenOrHasHiddenAncestor else { return false }
        return window.occlusionState.contains(.visible)
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusion { NotificationCenter.default.removeObserver(occlusion) }
        occlusion = window.map { window in
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.updateSeen() } // task-owner: the Diagnostics page; one visibility check
            }
        }
        updateSeen()
    }

    override public func viewDidHide() { super.viewDidHide(); updateSeen() }
    override public func viewDidUnhide() { super.viewDidUnhide(); updateSeen() }

    private func updateSeen() { model.setVisible(isSeen) }

    // MARK: Actions

    @objc private func copyReport() {
        copyButton.isEnabled = false
        Task { [weak self, model] in // task-owner: the Diagnostics page; one `cmux doctor` run
            let result = await model.reportText()
            guard let self else { return }
            copyButton.isEnabled = true
            switch result {
            case .success(let text):
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                note(DiagnosticsStrings.copied)
            case .failure(let failure): note(failure.message)
            }
        }
    }

    @objc private func saveBundle() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "cmux-doctor-\(Self.stamp()).json"
        panel.canCreateDirectories = true
        Task { [weak self, model] in // task-owner: the Diagnostics page; the save panel, then one `cmux doctor --bundle` run
            let response = if let window = self?.window { await panel.beginSheetModal(for: window) } else { panel.runModal() }
            guard response == .OK, let url = panel.url, let self else { return }
            saveButton.isEnabled = false
            let result = await model.saveBundle(to: url)
            saveButton.isEnabled = true
            switch result {
            case .success: note(DiagnosticsStrings.saved)
            case .failure(let failure): note(failure.message)
            }
        }
    }

    private func note(_ text: String) {
        status.stringValue = text
        status.textColor = Palette.textSecondary
    }

    nonisolated static func stamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    // MARK: Drawing

    private func render() {
        guard model.state != shownState else { return }
        shownState = model.state
        let next: NSView
        switch model.state {
        case .loading:
            next = Self.label(DiagnosticsStrings.loading, secondary: true)
        case .failed(let message):
            next = Self.label(message, secondary: true)
        case .report(let report):
            let sections = NSStackView(views: Self.sections(report).map { Self.section($0.0, $0.1) })
            sections.orientation = .vertical
            sections.alignment = .leading
            sections.spacing = 18
            next = sections
        }
        if let content { stack.removeArrangedSubview(content); content.removeFromSuperview() }
        stack.addArrangedSubview(next)
        content = next
    }

    /// The page's sections, in order, each a title and its rows.
    static func sections(_ r: DoctorReport) -> [(String, NSView)] {
        var sections: [(String, NSView)] = []
        let build = [(DiagnosticsStrings.version, [r.build.version, r.build.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")),
                     (DiagnosticsStrings.commit, r.build.commit ?? ""), (DiagnosticsStrings.channel, r.build.channel ?? "")]
            .filter { !$0.1.isEmpty }
        sections.append((DiagnosticsStrings.build, grid(nil, build.map { [$0.0, $0.1] })))
        sections.append((DiagnosticsStrings.counts, grid(nil, r.counts.map { [$0.name, "\($0.value)"] })))
        sections.append((DiagnosticsStrings.passes, grid(
            [DiagnosticsStrings.name, DiagnosticsStrings.count, DiagnosticsStrings.total, DiagnosticsStrings.share],
            r.passes.map { [$0.name, $0.count.map(String.init) ?? "", ms($0.totalMs), percent($0.share)] })))
        var stallLines = [DiagnosticsStrings.count, ">100 ms", ">250 ms"].enumerated().compactMap { i, name -> [String]? in
            [r.stalls.count, r.stalls.over100ms, r.stalls.over250ms][i].map { [name, "\($0)"] }
        }
        if let busy = r.stalls.mainThreadBusyShare { stallLines.append([DiagnosticsStrings.mainThreadBusy, percent(busy)]) }
        let stallSummary = grid(nil, stallLines)
        let worst = grid([DiagnosticsStrings.duration, DiagnosticsStrings.verdict, DiagnosticsStrings.stack],
                         r.stalls.worst.map { [ms($0.durationMs), $0.verdict ?? "", stackText($0.frames)] })
        let stalls = NSStackView(views: [stallSummary, worst])
        stalls.orientation = .vertical
        stalls.alignment = .leading
        sections.append((DiagnosticsStrings.stalls, stalls))
        sections.append((DiagnosticsStrings.frames, grid(
            [DiagnosticsStrings.surface, DiagnosticsStrings.count, ">8.3 ms", ">16.7 ms", "p50", "p95", "max"],
            r.frames.map { [$0.surface, $0.count.map(String.init) ?? "", $0.over8_3ms.map(String.init) ?? "",
                            $0.over16_7ms.map(String.init) ?? "", ms($0.p50Ms), ms($0.p95Ms), ms($0.maxMs)] })))
        sections.append((DiagnosticsStrings.processes, grid(
            [DiagnosticsStrings.name, DiagnosticsStrings.kind, DiagnosticsStrings.cpu, DiagnosticsStrings.memory, DiagnosticsStrings.wakeups],
            r.processes.map { [$0.name ?? $0.pid.map { "pid \($0)" } ?? "", $0.kind ?? "", $0.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "",
                               $0.memoryMB.map { String(format: "%.0f MB", $0) } ?? "", $0.wakeups.map(String.init) ?? ""] })))
        sections.append((DiagnosticsStrings.caches, grid(
            [DiagnosticsStrings.name, DiagnosticsStrings.hitRate, DiagnosticsStrings.hits, DiagnosticsStrings.misses],
            r.caches.map { [$0.name, percent($0.hitRate), $0.hits.map(String.init) ?? "", $0.misses.map(String.init) ?? ""] })))
        return sections
    }

    /// The first ``stackFrameCount`` frames, one per line.
    nonisolated static func stackText(_ frames: [String]) -> String {
        frames.prefix(stackFrameCount).joined(separator: "\n") + (frames.count > stackFrameCount ? "\n…" : "")
    }

    nonisolated static func ms(_ value: Double?) -> String { value.map { String(format: $0 < 10 ? "%.1f ms" : "%.0f ms", $0) } ?? "" }
    nonisolated static func percent(_ value: Double?) -> String { value.map { String(format: "%.1f%%", $0 * 100) } ?? "" }

    private static func section(_ title: String, _ body: NSView) -> NSView {
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: TypeScale.title, weight: TypeScale.emphasis)
        heading.textColor = Palette.textPrimary
        let section = NSStackView(views: [heading, body])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 6
        return section
    }

    private static func grid(_ header: [String]?, _ rows: [[String]]) -> NSView {
        guard !rows.isEmpty else { return label(DiagnosticsStrings.none, secondary: true) }
        var cells = rows.map { $0.enumerated().map { i, text in cell(text, numeric: i > 0, header: false) } }
        if let header { cells.insert(header.enumerated().map { i, text in cell(text, numeric: i > 0, header: true) }, at: 0) }
        let grid = NSGridView(views: cells)
        grid.rowSpacing = 3
        grid.columnSpacing = 16
        grid.yPlacement = .top
        for i in 1..<max(grid.numberOfColumns, 1) { grid.column(at: i).xPlacement = .trailing }
        return grid
    }

    private static func cell(_ text: String, numeric: Bool, header: Bool) -> NSView {
        let field = NSTextField(wrappingLabelWithString: text)
        field.isSelectable = true
        field.font = header ? .systemFont(ofSize: TypeScale.detail, weight: TypeScale.emphasis)
            : numeric ? .monospacedDigitSystemFont(ofSize: TypeScale.body, weight: .regular) : .systemFont(ofSize: TypeScale.body)
        field.textColor = header ? Palette.textSecondary : Palette.textPrimary
        if text.contains("\n") { field.font = .monospacedSystemFont(ofSize: TypeScale.detail, weight: .regular) }
        return field
    }

    private static func label(_ text: String, secondary: Bool) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: TypeScale.body)
        field.textColor = secondary ? Palette.textSecondary : Palette.textPrimary
        return field
    }
}

nonisolated extension InternalPageID {
    /// The Diagnostics page (``DiagnosticsPageView``).
    package static let diagnostics = InternalPageID(rawValue: "diagnostics")
}

/// The scroll view's document: top-down, so the page starts at its top.
private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
