import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextSignposts
import Observation
import QuartzCore

/// The palette surface: a Liquid Glass panel with the search bar, result
/// list, and footer, plus the Actions menu floating above the footer. Pure
/// AppKit. Renders from `PaletteModel` through Observation tracking and
/// applies only what changed, so an idle palette does no work.
final class PaletteContentView: NSView {
    let model: PaletteModel
    /// Called when Design tokens change the palette's size while it is open.
    var onPreferredSizeChange: ((CGSize) -> Void)?

    let searchBar = PaletteSearchBar()
    /// The v2 scope bar under the field (`PaletteV2Look.scoped`), in its own band.
    let scopeBar = PaletteScopeBarView(frame: .zero)
    private let stage = FlippedView()
    /// The panel's material: glass, or opaque under Reduce Transparency.
    let glass = Glass.makeOverlayPanel(cornerRadius: PaletteLayout.cornerRadius, tone: .neutralGlass(.transient))
    private let body = FlippedView()
    private let topRule = NSView()
    private let bottomRule = NSView()
    private let list = PaletteListView()
    /// The v2 rail left of the list (`PaletteV2Look.rail`), in the list's band.
    private let rail = PaletteRailView(frame: .zero)
    /// The list's insets above the first row and below the last (tests: the rows' gap to the panel).
    var listContentInsets: NSEdgeInsets { list.contentInsets }
    /// Hosts the results and fades them out at the top or bottom while more
    /// are hidden there.
    private lazy var listHost = ScrollEdgeFadeView(scrollView: list)
    private let emptyTitle = PaletteText.label(Typography.bodyEmphasized, tone: .secondary)
    /// The page's line under the field (`PaletteModel.fieldHint`).
    private let fieldHint = PaletteText.label(Typography.caption, tone: .tertiary)
    private let footer = PaletteFooterView()
    /// The detail pane right of the list (`experiments.palettePreview`), in the list's band.
    let previewPane = PalettePreviewPaneView(frame: .zero)
    let actionsMenuView = PaletteActionsMenuView()
    private let recorderView = PaletteShortcutRecorderView()
    private var recorderHeight: CGFloat = 0
    /// A click on a shortcut recorder choice.
    var onRecorderOption: ((PaletteShortcutOption) -> Void)? {
        get { recorderView.onChoose }
        set { recorderView.onChoose = newValue }
    }

    private var appliedResults = -1
    private var appliedScroll = -1
    private var appliedPage = -1
    private var appliedSize = CGSize.zero
    private var appliedTextSizes = PaletteLayout.textSizes
    private var menuHeight: CGFloat = 0; private var renderTracking: CancellableTracking.Held? // the armed tracking of render()
    private var actionsMenuFadingOut = false; private var actionsMenuGeneration = 0

    init(model: PaletteModel) {
        self.model = model
        super.init(frame: NSRect(origin: .zero, size: PaletteLayout.windowSize(model.experiments)))
        wantsLayer = true
        layer?.masksToBounds = false
        glass.translatesAutoresizingMaskIntoConstraints = true
        glass.contentView.addSubview(body)
        emptyTitle.stringValue = PaletteStrings.noResults
        emptyTitle.alignment = .center
        [topRule, bottomRule].forEach { $0.wantsLayer = true }
        fieldHint.isHidden = true
        [searchBar, fieldHint, topRule, listHost, emptyTitle, bottomRule, footer].forEach(body.addSubview)
        scopeBar.isHidden = true
        body.addSubview(scopeBar)
        rail.isHidden = true
        body.addSubview(rail)
        previewPane.isHidden = true
        body.addSubview(previewPane)
        stage.addSubview(glass)
        stage.addSubview(actionsMenuView)
        stage.addSubview(recorderView)
        actionsMenuView.isHidden = true
        recorderView.isHidden = true
        stage.wantsLayer = true
        addSubview(stage)
        wire()
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func focusField() {
        window?.makeFirstResponder(searchBar.field)
        if let editor = searchBar.field.currentEditor() as? NSTextView {
            applyEditorColors(editor)
            // A search query is not prose: no spelling, grammar or
            // replacement checks (their text checking ran on every open).
            editor.isContinuousSpellCheckingEnabled = false
            editor.isGrammarCheckingEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextCompletionEnabled = false
            editor.isAutomaticDataDetectionEnabled = false
            editor.isAutomaticLinkDetectionEnabled = false
        }
        let length = searchBar.field.stringValue.utf16.count
        searchBar.field.currentEditor()?.selectedRange = model.selectsQuery
            ? NSRange(location: 0, length: min(model.selectedQueryLength ?? length, length)) : NSRange(location: length, length: 0)
    }

    private func wire() {
        let model = model
        searchBar.onQueryChange = { model.query = $0 }
        searchBar.onPopTo = { model.pop(to: $0) }
        searchBar.onKeywordHint = { model.handle(.openActions) }
        searchBar.onRemoveToken = { model.removeToken(at: $0) }
        searchBar.onEscChip = { model.closeFromEscChip() }
        scopeBar.onChoose = { model.chooseScopeSegment($0) }
        list.onHover = { model.hover($0) }
        list.onPointerMove = { model.pointerMoved(over: $0) }
        list.onActivate = { model.activate(rowID: $0) }
        list.onMiddleClick = { model.closeRow(rowID: $0) }
        rail.onChoose = { model.chooseRail($0) }
        footer.onPrimary = { model.handle(.submit) }
        footer.onActions = { model.handle(.toggleActions) }
        footer.onCrumb = { model.openCrumb(at: $0) }
        footer.onClose = { model.handle(.closeItem) }
        actionsMenuView.onRun = { model.runActionsMenuCommand(at: $0) }
        actionsMenuView.onHover = { model.hoverActionsMenuCommand(at: $0) }
    }

    // MARK: Rendering

    private func observe() {
        renderTracking = CancellableTracking.track {
            render()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe() }
        }.registration.held
    }

    func render() {
        // Read every tracked input up front so tracking sees all of them.
        let resultsVersion = model.resultsVersion
        let sections = model.sections
        let selection = model.selectedRowID
        let hover = model.hoveredRowID
        let scroll = model.scrollRequest
        let pageToken = model.pageToken
        let menuState = model.actionsMenu
        let recorderState = model.shortcutRecorder
        let size = PaletteLayout.windowSize(model.experiments)
        let textSizes = PaletteLayout.textSizes

        if resultsVersion != appliedResults {
            appliedResults = resultsVersion
            list.setSections(sections)
            // The commit of the frame these rows draw in ends the typed query's marks (key.palette_query_*).
            let marks = model.queryFrames.takePending()
            if marks.rows != nil || marks.answer != nil {
                CommitBoundary().after { outcome in
                    if let rows = marks.rows { Signposter.key.end(.paletteQueryRows, rows, outcome) }
                    if let answer = marks.answer { Signposter.key.end(.paletteQueryAnswer, answer.interval, message: "rows=\(answer.rows)") }
                }
            }
        }
        list.setSelection(selection)
        list.setHover(hover)
        if scroll != appliedScroll {
            appliedScroll = scroll
            list.scrollToSelection()
        }
        let showEmpty = sections.isEmpty && !model.isLoading && !model.awaitsRank
        listHost.isHidden = showEmpty
        emptyTitle.isHidden = !showEmpty
        let railEntries = model.railEntries
        rail.update(entries: railEntries, chosen: model.railFilter)
        rail.isHidden = railEntries.isEmpty
        // The preview pane follows the highlighted row (the hovered one, else the selected one; the selected one
        // after a key moved it), as a page's live preview does; its facts are read for that row only.
        let previews = model.experiments.preview
        previewPane.isHidden = !previews
        if previews {
            let shownID = model.keyboardLeads ? selection : hover ?? selection
            previewPane.show(shownID.flatMap { id in sections.lazy.flatMap(\.rows).first { $0.id == id }?.item }, version: resultsVersion)
        }

        searchBar.update(
            query: model.query,
            placeholder: model.placeholder,
            chips: model.fieldScopeChips,
            rootTitle: model.navigation.graph.root.title,
            style: model.chipStyle,
            keywordHint: model.keywordHint?.title,
            isLoading: model.isLoading,
            tokens: model.fieldTokenChips,
            showsEscChip: model.experiments.look.isOn
        )
        let showsScopeBar = model.experiments.look.showsScopeBar
        if scopeBar.isHidden == showsScopeBar {
            scopeBar.isHidden = !showsScopeBar
            needsLayout = true
        }
        if showsScopeBar { scopeBar.update(selected: model.scopeSegment) }
        footer.update(
            pageTitle: model.prefixHints ?? model.pageTitle,
            // The scope hints ("@ Tabs  # Workspaces …") draw without the page's ⌘ icon, which read as a key held
            // with them (Leo 2026-11-22: "not even properly depicting the keys"), and keep its room for the hints.
            pageSymbol: model.prefixHints == nil ? model.pageSymbol : "",
            primaryTitle: model.primaryTitle,
            actionsEnabled: model.selectedItem?.isEnabled == true,
            closeTitle: model.selectedItem.flatMap { $0.isEnabled ? $0.closeCommand?.title : nil },
            crumbs: model.pageCrumbs,
            pill: previews
        )
        if fieldHint.stringValue != model.fieldHint ?? "" || fieldHint.isHidden != (model.fieldHint == nil) {
            fieldHint.stringValue = model.fieldHint ?? ""
            fieldHint.isHidden = model.fieldHint == nil
            needsLayout = true
        }
        if pageToken != appliedPage {
            appliedPage = pageToken
            focusField()
        }
        updateMenu(menuState)
        updateRecorder(recorderState)
        if textSizes != appliedTextSizes {
            // Labels keep the font they were made with; a text size or density change while the
            // palette exists resizes them (#26606).
            appliedTextSizes = textSizes
            refreshPaletteFonts()
            list.reloadRows()
            needsLayout = true
        }
        if size != appliedSize {
            appliedSize = size
            list.relayoutRows()
            onPreferredSizeChange?(size)
            needsLayout = true
        }
    }

    private func updateRecorder(_ state: PaletteShortcutRecorderState?) {
        guard let state else {
            recorderView.isHidden = true
            return
        }
        recorderView.update(state)
        recorderHeight = PaletteShortcutRecorderView.height(for: state)
        recorderView.isHidden = false
        needsLayout = true
    }

    private func updateMenu(_ state: PaletteActionsMenuState?) {
        guard let state else {
            if !actionsMenuView.isHidden, !actionsMenuFadingOut { animateActionsMenu(appearing: false) }
            return
        }
        actionsMenuView.update(state, alternateID: model.selectedItem?.alternate?.id)
        menuHeight = PaletteActionsMenuView.height(for: state)
        // Fading out counts as hidden, so a reopen retargets the fade.
        let wasHidden = actionsMenuView.isHidden || actionsMenuFadingOut
        needsLayout = true
        layoutSubtreeIfNeeded()
        if wasHidden { animateActionsMenu(appearing: true) }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        let margin = PaletteLayout.shadowMargin
        stage.frame = bounds
        glass.frame = NSRect(x: margin, y: margin, width: PaletteLayout.width(model.experiments), height: PaletteLayout.height(model.experiments))
        glass.cornerRadius = PaletteLayout.cornerRadius
        body.frame = CGRect(origin: .zero, size: glass.bounds.size)
        let width = body.bounds.width
        var y: CGFloat = 0
        searchBar.frame = NSRect(x: 0, y: y, width: width, height: PaletteLayout.searchHeight)
        y += PaletteLayout.searchHeight
        // The v2 scope bar's band (zero high in every other look).
        scopeBar.frame = NSRect(x: 0, y: y, width: width, height: PaletteLayout.scopeBarHeight(model.experiments))
        y += PaletteLayout.scopeBarHeight(model.experiments)
        // The hint takes its line from the top of the list.
        let fieldHintHeight = fieldHint.isHidden ? 0 : PaletteText.height(fieldHint) + Metrics.space2
        fieldHint.frame = body.pixelAligned(NSRect(x: PaletteLayout.horizontalPadding, y: y,
                                                   width: width - 2 * PaletteLayout.horizontalPadding, height: fieldHintHeight))
        y += fieldHintHeight
        topRule.frame = NSRect(x: 0, y: y, width: width, height: Metrics.dividerThickness)
        y += Metrics.dividerThickness
        // [rail: railWidth][list: listWidth][preview]; with no rail and no preview the list is the whole width.
        let listFrame = NSRect(x: PaletteLayout.railWidth(model.experiments), y: y, width: PaletteLayout.listWidth, height: PaletteLayout.listHeight - fieldHintHeight)
        listHost.frame = listFrame
        rail.frame = NSRect(x: 0, y: listFrame.minY, width: PaletteLayout.railWidth(model.experiments), height: listFrame.height)
        previewPane.frame = NSRect(x: listFrame.maxX, y: listFrame.minY, width: PaletteLayout.previewWidth(model.experiments), height: listFrame.height)
        list.contentInsets = NSEdgeInsets(top: PaletteLayout.listInset, left: 0, bottom: PaletteLayout.listInset, right: 0)
        let titleHeight = PaletteText.height(emptyTitle)
        let emptyTop = listFrame.midY - titleHeight / 2
        emptyTitle.frame = body.pixelAligned(NSRect(x: listFrame.minX, y: emptyTop, width: listFrame.width, height: titleHeight))
        y += PaletteLayout.listHeight - fieldHintHeight
        bottomRule.frame = NSRect(x: 0, y: y, width: width, height: Metrics.dividerThickness)
        y += Metrics.dividerThickness
        footer.frame = NSRect(x: 0, y: y, width: width, height: PaletteLayout.footerHeight)
        // The recorder floats over the top of the list, under the field.
        let recorderWidth = min(PaletteLayout.width(model.experiments) - 2 * Metrics.space6, PaletteLayout.actionsMenuWidth * 1.5)
        recorderView.frame = NSRect(x: glass.frame.midX - recorderWidth / 2, y: glass.frame.minY + PaletteLayout.searchHeight + Metrics.space4,
                                    width: recorderWidth, height: recorderHeight)
        let menuWidth = PaletteLayout.actionsMenuWidth
        actionsMenuView.frame = NSRect(
            // The preview look anchors it above the footer pill's Actions, at the pill's right end.
            x: glass.frame.maxX - menuWidth - (model.experiments.preview ? PaletteFooterView.pillTrailing : Metrics.space4),
            y: glass.frame.minY + y - menuHeight - Metrics.space2,
            width: menuWidth,
            height: menuHeight
        )
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    /// Theme colors, again on every theme change (the panel adopts the
    /// scope of the window it opens over).
    private func applyColors() {
        performWithTheme {
            glass.applyTheme()
            topRule.layer?.backgroundColor = Palette.separator.cgColor
            bottomRule.layer?.backgroundColor = Palette.separator.cgColor
            // The one popup elevation (POLISH: subtle shadows): its own, darker and wider, made the
            // palette heavier than every other popup.
            stage.shadow = PopupStyle.elevation2.shadow()
        }
        if let editor = searchBar.field.currentEditor() as? NSTextView { applyEditorColors(editor) }
    }

    /// Gray selection and caret; the system accent never shows.
    private func applyEditorColors(_ editor: NSTextView) {
        performWithTheme {
            editor.selectedTextAttributes = [.backgroundColor: Palette.selectionFill]
            editor.insertionPointColor = Palette.caret
        }
    }

    // MARK: Animation

    /// Opens with a fade and an `appear` spring from
    /// `Motion.panelOpenScale` about the panel's center. Reopening while the
    /// close still runs continues from what is on screen instead of
    /// restarting from zero.
    func animateIn() {
        guard let layer else { return }
        layoutSubtreeIfNeeded()
        let closing = layer.animation(forKey: "opacity") != nil
        Motion.overlays.set(layer, "opacity", to: Float(1), fade: .fadeIn, from: closing ? nil : Float(0))
        Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: CATransform3DIdentity), spring: .appear,
                   from: closing ? nil : NSValue(caTransform3D: panelScale(Motion.panelOpenScale)))
    }

    /// Closes faster than it opened: a `fadeOut` with a slight shrink to
    /// `Motion.panelCloseScale` about the center; calls `completion` when done.
    func animateOut(completion: @escaping @MainActor () -> Void) {
        guard let layer else {
            completion()
            return
        }
        CATransaction.begin()
        CATransaction.setMainCompletion(completion)
        Motion.overlays.set(layer, "opacity", to: Float(0), fade: .fadeOut)
        Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: panelScale(Motion.panelCloseScale)), movementFade: .fadeOut)
        CATransaction.commit()
    }

    /// Clears finished close animations so the next open starts clean.
    func resetAnimations() {
        layer?.removeAnimation(forKey: "opacity")
        layer?.removeAnimation(forKey: "sublayerTransform")
    }

    /// Center of the glass panel in this view's coordinates.
    var panelCenter: CGPoint {
        let margin = PaletteLayout.shadowMargin
        return CGPoint(x: margin + PaletteLayout.width(model.experiments) / 2, y: bounds.height - margin - PaletteLayout.height(model.experiments) / 2)
    }

    /// The panel scaled about its own center (`Motion.scale` accounts for
    /// the backing layer's (0, 0) anchor point).
    func panelScale(_ scale: CGFloat) -> CATransform3D {
        guard let layer else { return CATransform3DIdentity }
        return Motion.scale(scale, about: panelCenter, in: layer)
    }

    /// Shows or hides the Cmd-K Actions menu. The palette itself keeps its
    /// deliberate entrance motion, but this nested menu opens in one frame;
    /// closing may still fade and shrink toward `Motion.panelCloseScale`.
    func animateActionsMenu(appearing: Bool) {
        actionsMenuGeneration += 1; let gen = actionsMenuGeneration
        let view = actionsMenuView
        if appearing {
            actionsMenuFadingOut = false
            view.isHidden = false
            view.layer?.removeAnimation(forKey: "sublayerTransform")
            view.layer?.removeAnimation(forKey: "opacity")
            view.layer?.sublayerTransform = CATransform3DIdentity
            view.alphaValue = 1
            return
        }
        actionsMenuFadingOut = true
        if let layer = view.layer {
            Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: view.scaled(Motion.panelCloseScale)), movementFade: .fadeOut)
        }
        Motion.overlays.animate(.fadeOut, in: view, { view.animator().alphaValue = 0 }, completion: { [weak self] in
            guard let self, self.actionsMenuGeneration == gen, self.actionsMenuFadingOut else { return }
            self.actionsMenuFadingOut = false
            self.actionsMenuView.isHidden = true
        })
    }
}
