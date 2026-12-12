import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextSignposts
import Observation
import QuartzCore

/// The palette surface, Yab's field (yab-palette-spec.md): a Liquid Glass card with the search field, the result
/// list and the foot, with no line between them, plus the Actions panel over the foot's pill. Pure AppKit. Renders
/// from `PaletteModel` through Observation tracking and applies only what changed, so an idle palette does no work.
/// Nothing moves: it opens and closes in one frame, as Yab's field does.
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
    private let list = PaletteListView()
    /// The v2 rail left of the list (`PaletteV2Look.rail`), in the list's band.
    private let rail = PaletteRailView(frame: .zero)
    /// The list's insets above the first row and below the last (tests: the rows' gap to the panel).
    var listContentInsets: NSEdgeInsets { list.contentInsets }
    /// How far the list runs up under the field: the field's height over the list.
    private(set) var listUnderField: CGFloat = 0
    /// The list's scroller insets (tests: the thumb's track starts where the rows do).
    var listScrollerInsets: NSEdgeInsets { list.scrollerInsets }
    /// Hosts the results and fades them out at the top or bottom while more
    /// are hidden there.
    private lazy var listHost = ScrollEdgeFadeView(scrollView: list)
    /// The blur under the field while rows scroll up under it (`PaletteFieldBlurView`).
    private let fieldBlur = PaletteFieldBlurView()
    private let emptyTitle = PaletteText.label(PaletteLayout.rowFont, tone: .secondary)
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
        fieldHint.isHidden = true
        // The field and its hint stand above the list, which runs up under them.
        [listHost, fieldBlur, searchBar, fieldHint, emptyTitle, footer].forEach(body.addSubview)
        listHost.onEdgesChange = { [weak self] edges in self?.fieldBlur.show(edges.contains(.top)) }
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
        list.isCovered = { [weak self] point in
            guard let self else { return false }
            // The list runs up under the field; its rows there are faded and the field takes the pointer.
            return [actionsMenuView, recorderView, searchBar, scopeBar, fieldHint].contains { panel in
                !panel.isHidden && panel.bounds.contains(panel.convert(point, from: nil))
            }
        }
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
        actionsMenuView.onFocusFilter = { [weak self] in
            guard let self, searchBar.field.currentEditor() == nil else { return }
            focusField()  // a click in the actions panel's filter: the field takes the keys, as on open
        }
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
            hints: model.prefixHintItems,
            // The shortcut recorder takes the Actions panel's slot over the pill too.
            menuOpen: menuState != nil || recorderState != nil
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
        if let editor = searchBar.field.currentEditor() as? NSTextView { applyEditorColors(editor) }
        guard let state else {
            if !actionsMenuView.isHidden, !actionsMenuFadingOut { animateActionsMenu(appearing: false) }
            return
        }
        actionsMenuView.update(state, alternateID: model.selectedItem?.alternate?.id, closeID: model.selectedItem?.closeCommand?.id)
        menuHeight = PaletteActionsMenuView.height(for: state)
        // Fading out counts as hidden, so a reopen retargets the fade.
        let wasHidden = actionsMenuView.isHidden || actionsMenuFadingOut
        needsLayout = true
        layoutSubtreeIfNeeded()
        if wasHidden { animateActionsMenu(appearing: true) }
    }

    #if DEBUG
    var captureDebugDescription: String {
        let bodyChildren = body.subviews.map {
            "\(type(of: $0)):\($0.frame)/hidden=\($0.isHidden)/alpha=\($0.alphaValue)/layer=\($0.wantsLayer)"
        }.joined(separator: ",")
        return "content=\(frame) body=\(body.frame)/alpha=\(body.alphaValue) children=[\(bodyChildren)] search=\(searchBar.frame)/hidden=\(searchBar.isHidden) \(searchBar.captureDebugDescription) listHost=\(listHost.frame)/hidden=\(listHost.isHidden) \(list.captureDebugDescription)"
    }

    /// AppKit bitmap capture does not composite the scroll mask and backdrop the way the window server does.
    /// Keep the real search bar and table, using the same frames and insets without those effects.
    func prepareForOffscreenCapture() {
        fieldBlur.isHidden = true
        list.removeFromSuperview()
        body.replaceSubview(listHost, with: list)
        needsLayout = true
        searchBar.needsLayout = true
        layoutSubtreeIfNeeded()
        // Reparenting the scroll view bypasses the window-backed layout pass that normally
        // tiles its clip and document views. Force that pass before bitmap capture so the
        // table gets a non-zero frame and asks for its visible cells.
        list.tile()
        list.layoutSubtreeIfNeeded()
        list.documentView?.layoutSubtreeIfNeeded()
        list.prepareForOffscreenCapture()

        // `cacheDisplay` can reuse a view's backing cache when a subtree was laid out off-window.
        // Paint every descendant once after the reparenting, including text fields and table cells.
        func displayTree(_ view: NSView) {
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            for child in view.subviews { displayTree(child) }
            view.needsDisplay = true
            // `displayIfNeeded` skips windowless views. `display(_:)` forces their drawRect into
            // the backing store that `cacheDisplay` composites later.
            view.display(view.bounds)
        }
        displayTree(body)
    }
    #endif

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
        // No line between the field and its rows, nor above the foot (Yab: "No line between the field and its rows").
        // [rail: railWidth][list: listWidth][preview]; with no rail and no preview the list is the whole width.
        let listFrame = NSRect(x: PaletteLayout.railWidth(model.experiments), y: y, width: PaletteLayout.listWidth, height: PaletteLayout.listHeight - fieldHintHeight)
        // The list runs up under the field (Raycast's, Lucas 2026-12-08): a scrolled row fades by Raycast's measured
        // curve from the card's top (PaletteFieldBlurView.rowFade) and blurs under the field, and the field stays above
        // it, live for typing. At rest the top inset keeps every row below the field and nothing fades.
        let underField = listFrame.minY
        let scrollFrame = NSRect(x: listFrame.minX, y: 0, width: listFrame.width, height: listFrame.maxY)
        #if DEBUG
        if list.superview === body {
            list.frame = scrollFrame
        }
        #endif
        listHost.frame = scrollFrame
        listHost.topClip = 0
        listHost.topCurve = PaletteFieldBlurView.rowFade
        listUnderField = underField
        // No scroller inset of its own: AppKit already starts the thumb's track at the content inset (the field plus the
        // list's inset), so a thumb at the top of the list sits level with the first header. An inset here counted the
        // field twice and put the thumb a field's height lower (Lucas 2026-12-08: "it should be on the same line as the
        // Recent").
        list.scrollerInsets = NSEdgeInsets()
        fieldBlur.frame = NSRect(x: 0, y: 0, width: width, height: PaletteFieldBlurView.reach)
        rail.frame = NSRect(x: 0, y: listFrame.minY, width: PaletteLayout.railWidth(model.experiments), height: listFrame.height)
        previewPane.frame = NSRect(x: listFrame.maxX, y: listFrame.minY, width: PaletteLayout.previewWidth(model.experiments), height: listFrame.height)
        list.contentInsets = NSEdgeInsets(top: underField + PaletteLayout.listInset, left: 0, bottom: PaletteLayout.listInset, right: 0)
        let titleHeight = PaletteText.height(emptyTitle)
        let emptyTop = listFrame.midY - titleHeight / 2
        emptyTitle.frame = body.pixelAligned(NSRect(x: listFrame.minX, y: emptyTop, width: listFrame.width, height: titleHeight))
        y += PaletteLayout.listHeight - fieldHintHeight
        footer.frame = NSRect(x: 0, y: y, width: width, height: PaletteLayout.footerHeight)
        // The shortcut editor takes the Actions panel's place, over the foot at the bottom right (Lucas 2026-12-07: it
        // opened in the middle of the card).
        let recorderWidth = PaletteLayout.actionsMenuWidth
        recorderView.frame = NSRect(x: glass.frame.maxX - recorderWidth - PaletteFooterView.pillTrailing,
                                    y: glass.frame.maxY - PaletteLayout.footInset - recorderHeight,
                                    width: recorderWidth, height: recorderHeight)
        // The Actions panel rises over the foot's pill: 8 from the card's right and bottom edges (the pill steps aside).
        let menuWidth = PaletteLayout.actionsMenuWidth
        actionsMenuView.frame = NSRect(
            x: glass.frame.maxX - menuWidth - PaletteFooterView.pillTrailing,
            y: glass.frame.maxY - PaletteLayout.footInset - menuHeight,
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
            // The one popup elevation (POLISH: subtle shadows): its own, darker and wider, made the
            // palette heavier than every other popup.
            stage.shadow = PopupStyle.elevation2.shadow()
        }
        if let editor = searchBar.field.currentEditor() as? NSTextView { applyEditorColors(editor) }
    }

    /// Gray selection and caret; the system accent never shows. While the Actions panel is up the caret is the
    /// panel filter's, so the field's own is clear: one caret on screen.
    private func applyEditorColors(_ editor: NSTextView) {
        performWithTheme {
            editor.selectedTextAttributes = [.backgroundColor: Palette.selectionFill]
            let caret = model.actionsMenu == nil ? Palette.caret : .clear
            if editor.insertionPointColor != caret { editor.insertionPointColor = caret }
        }
    }

    // MARK: Showing

    /// Shows the panel in the next frame, whole: no fade and no scale (Yab's field opens with no motion; its fade was
    /// removed as slowness). A close that is still drawing ends.
    func animateIn() {
        guard let layer else { return }
        layoutSubtreeIfNeeded()
        resetAnimations()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = 1
        layer.sublayerTransform = CATransform3DIdentity
        CATransaction.commit()
    }

    /// Closes in one frame, then calls `completion`.
    func animateOut(completion: @escaping @MainActor () -> Void) {
        resetAnimations()
        completion()
    }

    /// Clears animations so the next open starts clean.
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

    /// Shows or hides the Cmd-K Actions menu. It opens as Raycast's Action Panel does: it grows out of its bottom
    /// trailing corner, over the foot's pill, from `Motion.panelOpenScale` on the `appear` spring while it fades in
    /// (`fadeIn`). A reopen during the close fades in from what is on screen. Reduce Motion drops the scale; with
    /// motion off it shows in one frame. It closes with a fade at full size.
    func animateActionsMenu(appearing: Bool) {
        actionsMenuGeneration += 1; let gen = actionsMenuGeneration
        let view = actionsMenuView
        if appearing {
            let onScreen = actionsMenuFadingOut ? view.layer?.presentation()?.opacity : nil
            actionsMenuFadingOut = false
            view.isHidden = false
            Motion.overlays.transaction(nil) {
                view.layer?.removeAnimation(forKey: "sublayerTransform"); view.layer?.removeAnimation(forKey: "opacity")
                view.layer?.sublayerTransform = CATransform3DIdentity
                view.alphaValue = 1
            }
            guard let layer = view.layer, Motion.overlays.canAnimate(in: view) else { return }
            Motion.overlays.set(layer, "opacity", to: NSNumber(value: Float(1)), fade: .fadeIn,
                                from: NSNumber(value: onScreen ?? 0))
            Motion.overlays.set(layer, "sublayerTransform", to: NSValue(caTransform3D: CATransform3DIdentity),
                                spring: .appear, from: NSValue(caTransform3D: view.scaled(Motion.panelOpenScale)))
            return
        }
        actionsMenuFadingOut = true
        Motion.overlays.transaction(nil) { view.layer?.removeAnimation(forKey: "sublayerTransform"); view.layer?.sublayerTransform = CATransform3DIdentity }
        Motion.overlays.animate(.fadeOut, in: view, { view.animator().alphaValue = 0 }, completion: { [weak self] in
            guard let self, self.actionsMenuGeneration == gen, self.actionsMenuFadingOut else { return }
            self.actionsMenuFadingOut = false
            self.actionsMenuView.isHidden = true
        })
    }
}
