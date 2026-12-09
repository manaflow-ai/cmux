public import AppKit
public import CmuxNextDesign
public import CmuxNextSidebar
public import CmuxNextUpdater

/// Interactive Light & Dark playground displaying every native Swift sidebar card, hover popover,
/// chat history block, and workspace group editor state inside a REAL cmux Swift `SidebarView`
/// populated with sample workspaces, groups, pinned rows, unread/working states, and footer spaces.
@MainActor
public final class SidebarCardsPlaygroundView: NSView {
    private static let sidebarWidth: CGFloat = 268
    private static let sidebarHeight: CGFloat = 520
    private static let popoverGap: CGFloat = 10
    private static let listWidth: CGFloat = 296

    private let themes: SidebarStatesPlaygroundThemes
    private let liveActions: SidebarCardLiveActions?
    private let appearancePicker = NSSegmentedControl(labels: ["Light + Dark", "Light", "Dark"], trackingMode: .selectOne, target: nil, action: nil)
    private let densityPicker = NSSegmentedControl(labels: ["Compact", "Comfortable", "Expanded"], trackingMode: .selectOne, target: nil, action: nil)
    private let categoryPicker = NSSegmentedControl(labels: SidebarCardsPlaygroundCategory.allCases.map(\.label), trackingMode: .selectOne, target: nil, action: nil)
    private let topBar = NSStackView()
    private let liveBar = NSStackView()
    private let listScroll = OverlayScrollView()
    private let listDocument = FlippedCanvasView()
    private let divider = NSView()
    private let scroll = OverlayScrollView()
    private let document = FlippedCanvasView()
    private var visibleSpecimens: [SidebarCardsPlaygroundSpecimen] = []
    private var selectedIndex = 0
    private var rowButtons: [SidebarCardsPlaygroundRowButton] = []
    private var retainedScopes: [ThemeScope] = []
    private var retainedSurfaces: [StaticSidebarUpdateSurfaces] = []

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
        super.init(frame: NSRect(x: 0, y: 0, width: 1320, height: 880))
        wantsLayer = true
        buildControls()
        rebuildCanvas()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildControls() {
        appearancePicker.selectedSegment = 0
        appearancePicker.target = self
        appearancePicker.action = #selector(filterChanged)

        let densities: [SidebarDensity] = [.compact, .comfortable, .expanded]
        densityPicker.selectedSegment = densities.firstIndex(of: DesignSettings.shared.sidebarSections.density) ?? 1
        densityPicker.target = self
        densityPicker.action = #selector(densityChanged)

        categoryPicker.selectedSegment = 0
        categoryPicker.target = self
        categoryPicker.action = #selector(filterChanged)

        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = Metrics.space3
        topBar.addArrangedSubview(appearancePicker)
        topBar.addArrangedSubview(densityPicker)
        topBar.addArrangedSubview(categoryPicker)
        topBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBar)

        liveBar.orientation = .horizontal
        liveBar.alignment = .centerY
        liveBar.spacing = Metrics.space2
        liveBar.translatesAutoresizingMaskIntoConstraints = false
        if liveActions != nil {
            let label = ChromeLabel(labelWithString: "Try in Live Sidebar:")
            label.font = Typography.caption
            label.textColor = .secondaryLabelColor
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

        listScroll.documentView = listDocument
        listScroll.hasVerticalScroller = true
        listScroll.drawsBackground = false
        listScroll.translatesAutoresizingMaskIntoConstraints = false
        SystemScrollers.followThin(listScroll)
        addSubview(listScroll)

        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        scroll.documentView = document
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        SystemScrollers.followThin(scroll)
        addSubview(scroll)

        let bodyTop = liveActions != nil ? liveBar.bottomAnchor : topBar.bottomAnchor
        var constraints = [
            topBar.topAnchor.constraint(equalTo: topAnchor, constant: Metrics.space3),
            topBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space5),
            listScroll.topAnchor.constraint(equalTo: bodyTop, constant: Metrics.space3),
            listScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            listScroll.widthAnchor.constraint(equalToConstant: Self.listWidth),
            listScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.topAnchor.constraint(equalTo: bodyTop, constant: Metrics.space3),
            divider.leadingAnchor.constraint(equalTo: listScroll.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.topAnchor.constraint(equalTo: bodyTop, constant: Metrics.space3),
            scroll.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ]
        if liveActions != nil {
            constraints += [
                liveBar.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: Metrics.space2),
                liveBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.space5),
            ]
        }
        NSLayoutConstraint.activate(constraints)
    }

    @objc private func filterChanged() { rebuildCanvas() }

    @objc private func densityChanged() {
        let densities: [SidebarDensity] = [.compact, .comfortable, .expanded]
        let index = densityPicker.selectedSegment
        if index >= 0, index < densities.count {
            DesignSettings.shared.sidebarSections.density = densities[index]
        }
        rebuildStage()
    }

    @objc private func selectSpecimen(_ sender: SidebarCardsPlaygroundRowButton) {
        guard sender.index != selectedIndex, sender.index >= 0, sender.index < visibleSpecimens.count else { return }
        selectedIndex = sender.index
        for row in rowButtons { row.isChosen = (row.index == selectedIndex) }
        rebuildStage()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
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

    private func selectedCategory() -> SidebarCardsPlaygroundCategory {
        SidebarCardsPlaygroundCategory(rawValue: categoryPicker.selectedSegment) ?? .all
    }

    private func rebuildCanvas() {
        let previousTitle = (selectedIndex >= 0 && selectedIndex < visibleSpecimens.count)
            ? visibleSpecimens[selectedIndex].title : nil
        let category = selectedCategory()
        visibleSpecimens = SidebarCardsPlaygroundSpecimen.all().filter { category == .all || $0.category == category }
        if let previousTitle, let kept = visibleSpecimens.firstIndex(where: { $0.title == previousTitle }) {
            selectedIndex = kept
        } else {
            selectedIndex = 0
        }
        rebuildList()
        rebuildStage()
    }

    private func rebuildList() {
        listDocument.subviews.forEach { $0.removeFromSuperview() }
        rowButtons = []
        let padX: CGFloat = 10
        let rowW = Self.listWidth - 2 * padX
        var y: CGFloat = 10
        for (idx, specimen) in visibleSpecimens.enumerated() {
            let row = SidebarCardsPlaygroundRowButton(index: idx, title: specimen.title, category: specimen.category.label)
            row.isChosen = (idx == selectedIndex)
            row.target = self
            row.action = #selector(selectSpecimen(_:))
            row.frame = NSRect(x: padX, y: y, width: rowW, height: 42)
            listDocument.addSubview(row)
            rowButtons.append(row)
            y += 46
        }
        listDocument.frame = NSRect(x: 0, y: 0, width: Self.listWidth, height: max(y + 10, bounds.height))
    }

    /// Mounts only the selected specimen's real `SidebarView` instances (at most 2: Light & Dark)
    /// so AppKit's `NSISEngine` stays small and state switching is instantaneous.
    private func rebuildStage() {
        document.subviews.forEach { $0.removeFromSuperview() }
        retainedScopes = []
        retainedSurfaces = []
        guard selectedIndex >= 0, selectedIndex < visibleSpecimens.count else { return }
        let specimen = visibleSpecimens[selectedIndex]
        let appearances = selectedAppearances()

        let pad: CGFloat = 20
        let pairGap: CGFloat = 24
        var y: CGFloat = pad

        let heading = ChromeLabel(labelWithString: "\(specimen.title) · \(DesignSettings.shared.sidebarSections.density.rawValue.capitalized)")
        heading.font = Typography.system(.default, size: 13, weight: .semibold)
        heading.textColor = .labelColor
        heading.frame = NSRect(x: pad, y: y, width: 920, height: 18)
        document.addSubview(heading)
        y += 26

        var x = pad
        var rowH: CGFloat = 0
        for appearance in appearances {
            let stage = buildRealSidebarStage(specimen: specimen, appearance: appearance)
            stage.frame.origin = NSPoint(x: x, y: y)
            document.addSubview(stage)
            x += stage.frame.width + pairGap
            rowH = max(rowH, stage.frame.height)
        }
        let contentW = max(x - pairGap + pad, scroll.bounds.width)
        document.frame = NSRect(x: 0, y: 0, width: contentW, height: max(y + rowH + pad, scroll.bounds.height))
    }

    /// Renders one real cmux Swift `SidebarView` in `appearance` (with optional anchored popover right
    /// beside it over a matching window canvas, so nothing ever floats on a blank background).
    private func buildRealSidebarStage(specimen: SidebarCardsPlaygroundSpecimen, appearance: SidebarStatesPlaygroundAppearance) -> NSView {
        let sideW = Self.sidebarWidth
        let sideH = Self.sidebarHeight
        let stagePad: CGFloat = 12
        let isDark = appearance == .dark

        let stage = FlippedCanvasView(frame: NSRect(x: 0, y: 0, width: sideW + 2 * stagePad, height: sideH + 2 * stagePad + 20))
        stage.wantsLayer = true
        stage.appearance = appearance.appearance
        // concentric-allow: outer stage wraps sidebarShell inset by stagePad.
        stage.layer?.cornerRadius = Metrics.cardCornerRadius + stagePad
        stage.layer?.cornerCurve = .continuous

        let scope = ThemeScope(level: .room)
        if let theme = themes.theme(appearance) {
            scope.setOverride(theme.spec, input: theme.input, animated: false)
        }
        scope.root(stage)
        retainedScopes.append(scope)
        // glass-opaque-allow: playground window canvas backing the real sidebar and anchored popover.
        stage.layer?.backgroundColor = scope.perform { Palette.windowBackground.withAlphaComponent(1) }.cgColor
        stage.layer?.borderWidth = 0.5
        stage.layer?.borderColor = (isDark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.08)).cgColor

        let badge = ChromeLabel(labelWithString: appearance.title)
        scope.perform {
            badge.font = Typography.caption
            badge.textColor = Palette.textTertiary
        }
        badge.frame = NSRect(x: stagePad, y: 6, width: sideW, height: 14)
        stage.addSubview(badge)

        let sidebarFrame = NSRect(x: stagePad, y: 24, width: sideW, height: sideH)
        let sidebarShell = FlippedCanvasView(frame: sidebarFrame)
        sidebarShell.wantsLayer = true
        sidebarShell.layer?.cornerRadius = Metrics.cardCornerRadius
        sidebarShell.layer?.cornerCurve = .continuous
        sidebarShell.layer?.masksToBounds = true
        sidebarShell.layer?.borderWidth = 0.5
        sidebarShell.layer?.borderColor = (isDark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.10)).cgColor
        stage.addSubview(sidebarShell)

        let surfaces = specimen.surfaces?()
        if let surfaces { retainedSurfaces.append(surfaces) }

        func popoverOriginY(for panel: NSView) -> CGFloat {
            if specimen.popoverAnchor == .openGroup {
                return min(sidebarFrame.minY + 216, max(sidebarFrame.minY + 12, sidebarFrame.maxY - panel.frame.height))
            }
            return max(sidebarFrame.minY + 12, sidebarFrame.maxY - 38 - panel.frame.height)
        }

        var popoverView: NSView?
        scope.perform {
            _ = SidebarCardPreviewFactory.makeRealSidebar(
                in: sidebarShell,
                width: sideW,
                height: sideH,
                design: DesignSettings.shared,
                updateCard: specimen.updateCard,
                updatedCard: specimen.updatedCard,
                noticeCard: specimen.noticeCard,
                chatHistory: specimen.chatHistory,
                updateSurfaces: surfaces
            )

            if let makePopover = specimen.popover {
                let panel = makePopover(stage) { [weak stage] resizedPanel in
                    guard let stage else { return }
                    resizedPanel.frame.origin.y = popoverOriginY(for: resizedPanel)
                    stage.frame.size = NSSize(
                        width: max(sidebarFrame.maxX, resizedPanel.frame.maxX) + stagePad,
                        height: max(sidebarFrame.maxY, resizedPanel.frame.maxY) + stagePad
                    )
                }
                panel.frame.origin = NSPoint(x: sidebarFrame.maxX + Self.popoverGap, y: popoverOriginY(for: panel))
                popoverView = panel
            }
        }
        // Re-commit ThemeScope now that real sidebar and popover subtrees are attached.
        scope.root(stage)

        stage.frame.size = NSSize(
            width: max(sidebarFrame.maxX, popoverView?.frame.maxX ?? 0) + stagePad,
            height: max(sidebarFrame.maxY, popoverView?.frame.maxY ?? 0) + stagePad
        )
        return stage
    }

    private final class FlippedCanvasView: NSView {
        nonisolated override var isFlipped: Bool { true }
    }
}
