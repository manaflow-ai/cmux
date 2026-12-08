public import AppKit
public import CmuxNextDesign
public import CmuxNextSidebar
public import CmuxNextUpdater

/// Callbacks that trigger real sidebar card states in the active window's live sidebar.
@MainActor
public struct SidebarCardLiveActions {
    public var showUpdated: () -> Void
    public var showStaged: () -> Void
    public var showAvailable: () -> Void
    public var showNewest: () -> Void
    public var showTip: () -> Void
    public var showStar: () -> Void
    public var clearAll: () -> Void

    public init(showUpdated: @escaping () -> Void, showStaged: @escaping () -> Void,
                showAvailable: @escaping () -> Void, showNewest: @escaping () -> Void,
                showTip: @escaping () -> Void, showStar: @escaping () -> Void,
                clearAll: @escaping () -> Void) {
        self.showUpdated = showUpdated
        self.showStaged = showStaged
        self.showAvailable = showAvailable
        self.showNewest = showNewest
        self.showTip = showTip
        self.showStar = showStar
        self.clearAll = clearAll
    }
}

/// Interactive Light & Dark playground displaying every native Swift sidebar card, hover popover,
/// chat history block, and workspace group editor state side by side, plus live-sidebar triggers.
@MainActor
public final class SidebarCardsPlaygroundView: NSView {
    private let themes: SidebarStatesPlaygroundThemes
    private let liveActions: SidebarCardLiveActions?
    private let appearancePicker = NSSegmentedControl(labels: ["Light + Dark", "Light", "Dark"], trackingMode: .selectOne, target: nil, action: nil)
    private let densityPicker = NSSegmentedControl(labels: ["Compact", "Comfortable", "Expanded"], trackingMode: .selectOne, target: nil, action: nil)
    private let topBar = NSStackView()
    private let liveBar = NSStackView()
    private let scroll = OverlayScrollView()
    private let document = FlippedCanvasView()
    private var columnScopes: [ThemeScope] = []

    public convenience init(themes: SidebarStatesPlaygroundThemes, updater: UpdaterService?) {
        let actions: SidebarCardLiveActions? = updater.map { updater in
            SidebarCardLiveActions(
                showUpdated: { [weak updater] in
                    guard let updater else { return }
                    updater.debugStage(version: nil, notes: nil)
                    updater.debugShowTip(nil)
                    _ = updater.whatsNew.debugPretendUpdated(from: "0.0.1")
                },
                showStaged: { [weak updater] in
                    guard let updater else { return }
                    updater.whatsNew.dismissUpdated()
                    _ = UpdateSimulation.stageSample(updater, version: nil, changes: nil)
                },
                showAvailable: { [weak updater] in
                    guard let updater else { return }
                    updater.whatsNew.dismissUpdated()
                    updater.debugStage(version: nil, notes: nil)
                    updater.debugShowFound(version: "1.99.0", asked: true)
                },
                showNewest: { [weak updater] in
                    guard let updater else { return }
                    updater.whatsNew.dismissUpdated()
                    updater.debugShowGettingNewest(pulled: true)
                },
                showTip: { [weak updater] in
                    guard let updater else { return }
                    updater.whatsNew.dismissUpdated()
                    updater.debugStage(version: nil, notes: nil)
                    updater.debugShowTip(TipCatalog.all.first?.id)
                },
                showStar: { [weak updater] in
                    guard let updater else { return }
                    updater.whatsNew.dismissUpdated()
                    updater.debugStage(version: nil, notes: nil)
                    _ = updater.debugStarPrompt(press: nil)
                },
                clearAll: { [weak updater] in
                    guard let updater else { return }
                    updater.whatsNew.dismissUpdated()
                    updater.debugStage(version: nil, notes: nil)
                    updater.debugShowTip(nil)
                }
            )
        }
        self.init(themes: themes, liveActions: actions)
    }

    public init(themes: SidebarStatesPlaygroundThemes, liveActions: SidebarCardLiveActions? = nil) {
        self.themes = themes
        self.liveActions = liveActions
        super.init(frame: NSRect(x: 0, y: 0, width: 1200, height: 860))
        wantsLayer = true
        buildControls()
        rebuildCanvas()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildControls() {
        appearancePicker.selectedSegment = 0
        appearancePicker.target = self
        appearancePicker.action = #selector(appearanceChanged)

        let densities: [SidebarDensity] = [.compact, .comfortable, .expanded]
        densityPicker.selectedSegment = densities.firstIndex(of: DesignSettings.shared.sidebarSections.density) ?? 1
        densityPicker.target = self
        densityPicker.action = #selector(densityChanged)

        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = Metrics.space4
        topBar.addArrangedSubview(appearancePicker)
        topBar.addArrangedSubview(densityPicker)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBar)

        liveBar.orientation = .horizontal
        liveBar.alignment = .centerY
        liveBar.spacing = Metrics.space2
        liveBar.translatesAutoresizingMaskIntoConstraints = false
        if liveActions != nil {
            let label = ChromeLabel(labelWithString: "Try in Live Sidebar:")
            label.font = Typography.caption
            label.textColor = Palette.textSecondary
            liveBar.addArrangedSubview(label)
            let specs: [(String, Selector)] = [
                ("Updated", #selector(triggerUpdated)),
                ("Staged Update", #selector(triggerStaged)),
                ("Update Available", #selector(triggerAvailable)),
                ("Getting Newest", #selector(triggerNewest)),
                ("Tip", #selector(triggerTip)),
                ("GitHub Star", #selector(triggerStar)),
                ("Clear", #selector(triggerClear)),
            ]
            for (title, selector) in specs {
                let btn = NSButton(title: title, target: self, action: selector)
                btn.bezelStyle = .rounded
                btn.controlSize = .small
                liveBar.addArrangedSubview(btn)
            }
            addSubview(liveBar)
        }

        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        SystemScrollers.followThin(scroll)
        addSubview(scroll)

        var constraints = [
            topBar.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space3),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space5),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        if liveActions != nil {
            constraints += [
                liveBar.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: Metrics.space2),
                liveBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space5),
                scroll.topAnchor.constraint(equalTo: liveBar.bottomAnchor, constant: Metrics.space3),
            ]
        } else {
            constraints.append(scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: Metrics.space3))
        }
        NSLayoutConstraint.activate(constraints)
    }

    @objc private func appearanceChanged() { rebuildCanvas() }

    @objc private func densityChanged() {
        let densities: [SidebarDensity] = [.compact, .comfortable, .expanded]
        let index = densityPicker.selectedSegment
        if index >= 0, index < densities.count {
            DesignSettings.shared.sidebarSections.density = densities[index]
        }
        rebuildCanvas()
    }

    @objc private func triggerUpdated() { liveActions?.showUpdated() }
    @objc private func triggerStaged() { liveActions?.showStaged() }
    @objc private func triggerAvailable() { liveActions?.showAvailable() }
    @objc private func triggerNewest() { liveActions?.showNewest() }
    @objc private func triggerTip() { liveActions?.showTip() }
    @objc private func triggerStar() { liveActions?.showStar() }
    @objc private func triggerClear() { liveActions?.clearAll() }

    private func selectedAppearances() -> [SidebarStatesPlaygroundAppearance] {
        switch appearancePicker.selectedSegment {
        case 1: [.light]
        case 2: [.dark]
        default: [.light, .dark]
        }
    }

    private func rebuildCanvas() {
        document.subviews.forEach { $0.removeFromSuperview() }
        columnScopes = []
        let appearances = selectedAppearances()
        let colWidth: CGFloat = 420
        let pad: CGFloat = 20
        var x: CGFloat = pad
        var maxH: CGFloat = 0

        for appearance in appearances {
            let column = buildColumn(appearance: appearance, width: colWidth)
            column.frame.origin = NSPoint(x: x, y: pad)
            document.addSubview(column)
            maxH = max(maxH, column.frame.maxY)
            x += colWidth + pad
        }
        document.frame = NSRect(x: 0, y: 0, width: max(x, bounds.width), height: maxH + pad)
    }

    private func buildColumn(appearance: SidebarStatesPlaygroundAppearance, width: CGFloat) -> NSView {
        let col = FlippedCanvasView(frame: NSRect(x: 0, y: 0, width: width, height: 100))
        col.wantsLayer = true
        col.appearance = appearance.appearance
        col.layer?.cornerRadius = Metrics.cardCornerRadius
        col.layer?.cornerCurve = .continuous

        let scope = ThemeScope(level: .room)
        if let theme = themes.theme(appearance) { scope.setOverride(theme.spec, input: theme.input, animated: false) }
        scope.root(col)
        columnScopes.append(scope)
        // glass-opaque-allow: solid playground backdrop simulating the sidebar window behind glass cards.
        col.layer?.backgroundColor = scope.perform { Palette.windowBackground.withAlphaComponent(1) }.cgColor

        let pad: CGFloat = 20
        let cardW: CGFloat = 248
        let popoverW: CGFloat = 340
        var y: CGFloat = pad

        func addHeader(_ title: String) {
            let label = ChromeLabel(labelWithString: title)
            scope.perform {
                label.font = Typography.system(.default, size: 14, weight: .semibold)
                label.textColor = Palette.textPrimary
            }
            label.frame = NSRect(x: pad, y: y, width: width - 2 * pad, height: 22)
            col.addSubview(label)
            y += 28
        }

        func addEntry(_ title: String, _ view: NSView) {
            let caption = ChromeLabel(labelWithString: title)
            scope.perform {
                caption.font = Typography.caption
                caption.textColor = Palette.textSecondary
            }
            caption.frame = NSRect(x: pad, y: y, width: width - 2 * pad, height: 16)
            col.addSubview(caption)
            y += 20
            view.frame.origin = NSPoint(x: pad, y: y)
            col.addSubview(view)
            view.layoutSubtreeIfNeeded()
            y += view.frame.height + 18
        }

        addHeader("\(appearance.title) · \(DesignSettings.shared.sidebarSections.density.rawValue.capitalized)")

        scope.perform {
            let highlight = SidebarCardsPlaygroundSamples.updatedWithHighlight(background: false)
            let updated1 = UpdatedCardView()
            updated1.text = highlight
            addEntry("Updated to Nightly — Highlight (hover for ×)",
                     SidebarCardPreviewFactory.glassCard(updated1, width: cardW, height: updated1.fittingHeight(width: cardW), hoverClose: true))

            let updatedBg = UpdatedCardView()
            updatedBg.text = SidebarCardsPlaygroundSamples.updatedWithHighlight(background: true)
            addEntry("Updated to Nightly — Background Relaunch",
                     SidebarCardPreviewFactory.glassCard(updatedBg, width: cardW, height: updatedBg.fittingHeight(width: cardW), hoverClose: true))

            let updatedBrief = UpdatedCardView()
            updatedBrief.text = SidebarCardsPlaygroundSamples.updatedBrief()
            addEntry("Updated to Nightly — Brief (no changes)",
                     SidebarCardPreviewFactory.glassCard(updatedBrief, width: cardW, height: updatedBrief.fittingHeight(width: cardW), hoverClose: true))

            let notes = UpdatedNotesView()
            notes.text = highlight
            addEntry("Updated to Nightly — Hover Notes Popover",
                     SidebarCardPreviewFactory.glassCard(notes, width: popoverW, height: notes.fittingHeight(width: popoverW)))

            addEntry("Restart to Update — Staged Card",
                     SidebarCardPreviewFactory.updateCard(SidebarCardsPlaygroundSamples.stagedUpdateCard(installing: false), width: cardW))

            addEntry("Restart to Update — Installing…",
                     SidebarCardPreviewFactory.updateCard(SidebarCardsPlaygroundSamples.stagedUpdateCard(installing: true), width: cardW))

            let readyRich = UpdateReadyHighlightsView()
            readyRich.text = highlight
            let readyRichCard = SidebarCardPreviewFactory.glassCard(readyRich, width: popoverW, height: min(360, readyRich.fittingHeight(width: popoverW)))
            readyRich.onHeightChange = { [weak self, weak readyRich, weak readyRichCard] in
                guard let readyRich, let readyRichCard else { return }
                readyRichCard.frame.size.height = min(460, readyRich.fittingHeight(width: popoverW))
                self?.relayoutColumn(col)
            }
            addEntry("Restart to Update — Hover Highlights (rich + PRs, click version/PRs)", readyRichCard)

            let readyBrief = UpdateReadyHighlightsView()
            readyBrief.text = SidebarCardsPlaygroundSamples.updatedBrief()
            let briefW = readyBrief.preferredWidth
            let readyBriefCard = SidebarCardPreviewFactory.glassCard(readyBrief, width: briefW, height: readyBrief.fittingHeight(width: briefW))
            readyBrief.onHeightChange = { [weak self, weak readyBrief, weak readyBriefCard] in
                guard let readyBrief, let readyBriefCard else { return }
                let w = readyBrief.preferredWidth
                readyBriefCard.frame.size = NSSize(width: w, height: readyBrief.fittingHeight(width: w))
                self?.relayoutColumn(col)
            }
            addEntry("Restart to Update — Hover Highlights (brief, click version)", readyBriefCard)

            addEntry("Notice — Update Available",
                     SidebarCardPreviewFactory.noticeCard(SidebarCardsPlaygroundSamples.updateAvailableNotice(), width: cardW))
            addEntry("Notice — Downloading Update (62%)",
                     SidebarCardPreviewFactory.noticeCard(SidebarCardsPlaygroundSamples.downloadingNotice(), width: cardW))
            addEntry("Notice — Getting Newest Build (pulled)",
                     SidebarCardPreviewFactory.noticeCard(SidebarCardsPlaygroundSamples.gettingNewestNotice(), width: cardW))
            addEntry("Notice — Did You Know Tip",
                     SidebarCardPreviewFactory.noticeCard(SidebarCardsPlaygroundSamples.tipNotice(), width: cardW))
            addEntry("Notice — Star cmux on GitHub",
                     SidebarCardPreviewFactory.noticeCard(SidebarCardsPlaygroundSamples.starNotice(), width: cardW))

            addEntry("Sidebar Chat History — Pinned & Earlier (click Earlier / Show More)",
                     SidebarCardPreviewFactory.chatHistory(state: SidebarCardsPlaygroundSamples.chatHistoryState(), width: cardW))

            let (group, items) = SidebarCardsPlaygroundSamples.groupEditorSample()
            addEntry("Workspace Group Editor — Native Swatches & Actions",
                     SidebarCardPreviewFactory.groupEditor(group: group, items: items, width: SidebarGroupEditor.width))
        }

        col.frame.size.height = y + pad
        return col
    }

    private func relayoutColumn(_ col: NSView) {
        var y: CGFloat = 20
        for (idx, sub) in col.subviews.enumerated() {
            sub.frame.origin.y = y
            if idx == 0 { y += 28 }
            else if idx % 2 == 1 { y += 20 }
            else { y += sub.frame.height + 18 }
        }
        col.frame.size.height = y + 20
        let maxH = document.subviews.map(\.frame.maxY).max() ?? 0
        document.frame.size.height = maxH + 20
    }
}

private final class FlippedCanvasView: NSView {
    nonisolated override var isFlipped: Bool { true }
}
