#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import OSLog
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard
let metalListLog = Logger(subsystem: "dev.cmux.mobile", category: "workspaces-metal")

/// Whether the Workspaces list draws with Metal (`devswitch.workspaces.metal`, read live, or `CMUX_METAL_LIST=1` at
/// launch).
public enum WorkspacesMetalList {
    static var isOn: Bool {
        launchedOn || DevSwitch.workspacesMetalList.current() == "on"
    }

    /// `CMUX_METAL_LIST=1` in the launch's environment, read once. Read at each call, it built the whole environment
    /// dictionary on every model and apply: 3 of the 9 samples the model took over 14 folds at n5000.
    static let launchedOn: Bool = {
        environmentReads += 1
        return ProcessInfo.processInfo.environment["CMUX_METAL_LIST"] == "1"
    }()

    /// Times the environment was read for `launchedOn` (tests: once, however often `isOn` is asked). Written only by
    /// `launchedOn`'s one-time initializer.
    nonisolated(unsafe) private(set) static var environmentReads = 0
}

/// What the Metal list asks of its owner besides `WorkspacesCollectionActions`: the SwiftUI cells did these
/// themselves (a row's button, a header's button, the rows' accessibility actions, the rename alert).
@MainActor
struct WorkspacesMetalActions {
    /// A tap on an item (a row opens its workspace, a group header folds or unfolds its group).
    var tap: (String, WorkspacesListItem) -> Void
    /// A finger came down on a row (its warm ahead, `rowPressBegan`).
    var pressBegan: (String, WorkspacesListItem) -> Void
    /// A VoiceOver action by its name (`WorkspacesMetalActionName`).
    var accessibility: (String, WorkspacesListItem, String) -> Void
}

/// The Workspaces list drawn by the shared Metal renderer (`CmuxMetalList`), fed the same model as
/// `WorkspacesCollection`: the owner's store, grouping and list model are unchanged; only the drawing is.
struct WorkspacesMetalCollection: UIViewRepresentable {
    let model: WorkspacesListModel
    let actions: WorkspacesCollectionActions
    let metal: WorkspacesMetalActions
    let control: WorkspacesListControl
    let membershipKey: Int

    func makeCoordinator() -> WorkspacesMetalController { WorkspacesMetalController(control: control) }

    func makeUIView(context: Context) -> WorkspacesMetalContainerView {
        context.coordinator.makeView(shaders: context.environment.workspacesListShaders)
    }

    func updateUIView(_ view: WorkspacesMetalContainerView, context: Context) {
        let animated = context.transaction.animation != nil && !context.transaction.disablesAnimations
        context.coordinator.update(model: model, actions: actions, metal: metal, animated: animated, membershipKey: membershipKey)
        context.coordinator.setBottomRoom(context.environment.cmuxMobileFloatingBottomRoom)
        context.coordinator.setBannerInset(context.environment.cmuxMobileBannerInset)
    }
}

/// The Metal list's container: the list, its insets from the bars, and its screen's content scroll view (the
/// navigation bar's scroll edge and the tab bar's minimize follow it).
final class WorkspacesMetalContainerView: UIView {
    private(set) var list: MetalListView?
    var onInsetsChange: (() -> Void)?
    var onWindowChange: (() -> Void)?

    func install(_ list: MetalListView) {
        self.list = list
        list.frame = bounds
        list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(list)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        onInsetsChange?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onInsetsChange?()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
        #if DEBUG
        if window != nil { WorkspacesMetalDragHoldProbe.shared.shown("metal") }
        #endif
        guard window != nil, let scroll = list?.scrollView else { return }
        var responder: UIResponder? = self
        while let next = responder?.next, !(next is UIViewController) { responder = next }
        // The navigation bar reads its top view controller's content scroll view; SwiftUI hosts this view in
        // controllers under it, so every one up to the navigation controller's child names the list.
        var controller = responder?.next as? UIViewController
        while let current = controller {
            current.setContentScrollView(scroll, for: .top)
            current.setContentScrollView(scroll, for: .bottom)
            if current.parent is UINavigationController { break }
            controller = current.parent
        }
    }
}

/// The Metal Workspaces list's controller: model in, snapshot out, with today's list's rules for when a model
/// shows (one apply per run-loop turn; held from a drag's lift until a model shows its drop: the same `RowDrag`
/// and `DropSettle` as `WorkspacesCollection+Drag.swift`), and the cells' behaviour around the drawing (taps,
/// the press fill, menus, swipe actions, inline rename, VoiceOver actions, the SwiftUI Mac lines over the list).
@MainActor
final class WorkspacesMetalController: NSObject {
    let control: WorkspacesListControl
    let presenter = WorkspacesMetalPresenter()
    private(set) var container: WorkspacesMetalContainerView?
    var list: MetalListView? { container?.list }
    var actions: WorkspacesCollectionActions?
    var metal: WorkspacesMetalActions?

    /// The items and sections shown now.
    var items: WorkspacesListItems = [:]
    var shownSections: [ListSectionIDs] = []
    var pending: WorkspacesListModel?
    var pendingAnimated = false
    /// The last model applied (a refused drop shows it again).
    var lastModel: WorkspacesListModel?
    var rowDrag: RowDrag?
    var dropSettle: DropSettle?
    var dropSettleTimer: Timer?
    private(set) var animatedApplyCount = 0
    private(set) var applyCount = 0
    var rowDragBegan = 0
    var rowDropCount = 0
    var applyScheduled = false
    /// A model with workspace rows has been shown: the first one is drawn with its commit (`update`).
    private(set) var showedRows = false
    private var membershipKey: Int?
    /// The model whose rows are shown (its `version`); -1: none, or an order no model has (a drop the list made).
    private var shownVersion = -1
    /// Of the models waiting since the shown one, when each was patched from the one before (same sections): the
    /// items they changed, and those that moved within their section. Nil: the next apply compares the whole list.
    var pendingItems: Set<String>?
    private var pendingMoves: Set<String> = []
    let snapshots = WorkspacesMetalSnapshotBuilder()
    #if DEBUG
    let frameWhy = WorkspacesMetalFrameWhy()
    let openTrace = WorkspacesMetalOpenTrace()
    #endif
    /// The working rows' spinners and shimmers, turned by Core Animation over the drawing.
    let animations = WorkspacesMetalAnimations()
    private var hosted: [String: UIHostingController<AnyView>] = [:]
    /// The item each hosted view was measured for, and the list's width then.
    private var hostedItems: [String: WorkspacesListItem] = [:]
    private var hostedWidth: CGFloat = 0
    /// The text size the hosted items were measured at: another size measures them again (`textSizeChanged`).
    var hostedTextSize: UIContentSizeCategory?
    /// SwiftUI items measured (tests).
    private(set) var hostedMeasures = 0
    private var bottomRoom: CGFloat = 0
    private var bannerInset: CGFloat = 0
    private var keyboardEnd: CGRect?
    private var pullToRefresh: ListPullToRefresh?
    private var offsetObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    /// The swipe actions shown on a row (`WorkspacesMetalController+Swipe.swift`).
    var swipe: WorkspacesMetalSwipe?
    /// When a change animates (`WorkspacesMetalController+Motion.swift`).
    var rules = WorkspacesMetalMotionRules()
    /// What waits for the list's own scroll to end (`WorkspacesMetalController+Reveal.swift`).
    var scrollCompletions: [() -> Void] = []
    /// Reveal Workspace in List's fading fill (tests).
    weak var revealedFill: UIView?
    /// A finger moves the list: on it, or its coast (UIKit's flags; tests stand in for a finger).
    var fingerMoves: @MainActor (UIScrollView) -> Bool = { $0.isTracking || $0.isDragging || $0.isDecelerating }
    var pressedID: String?
    /// The press that ended last and when, and a tap's press to let go once its fold is drawn (`+Press.swift`).
    var lastPressEnd: (id: String, at: CFTimeInterval)?
    var tapPress = WorkspacesMetalTapPress()
    /// A held row's press until it lifts (`+HoldPress.swift`).
    let holdPress = WorkspacesMetalHoldPress()

    init(control: WorkspacesListControl) {
        self.control = control
        super.init()
        control.metal = self
    }

    /// The UICollectionView list's motion:
    /// - rows that move, come and go: UIKit's own batch update (`apply(_:animatingDifferences:)`), a 0.3 s spring with
    ///   no bounce, coming and going rows fading where they stand. Fitted to the UIKit list's group fold and unfold in
    ///   the parity run's video (69ac7ef7): response 0.31 and 0.29 s, damping 1 (a 0.3 s ease in and out, used before,
    ///   is the live path's, off by default);
    /// - a row's parts: SwiftUI's `theme.motion.smooth` (a 0.35 s spring, no bounce: the chevron, dimming), the status
    ///   mark on `theme.motion.snap` (0.25 s), the pin glyph fading in from 0.6 of its size
    ///   (`.opacity.combined(with: .scale(scale: 0.6))`), the status line cross-fading (`.contentTransition(.opacity)`);
    /// - no selection motion: the fill is on or off with the row, as `RowPressStyle`;
    /// - a group header's press fill (`+Press.swift`).
    static var motion: CmuxMetalListCore.ListMotion {
        var motion = CmuxMetalListCore.ListMotion.default
        let batch = ListCurve.spring(ListSpring(response: 0.3, dampingFraction: 1))
        motion.move = batch
        motion.insert = batch
        motion.remove = batch
        motion.insertOffset = 0
        motion.insertScale = 1
        motion.removeOffset = 0
        motion.primitive = .spring(ListSpring(response: 0.35, dampingFraction: 1))
        // A folded group's count shows and goes at once, in the fold's first frame, as the UIKit list's header (its
        // SwiftUI `.animation(smooth, value: isCollapsed)` turns the chevron alone); the batch apply faded it.
        motion.primitiveCurves = ["mark": .spring(ListSpring(response: 0.25, dampingFraction: 1)),
                                  Self.pressFillTag: Self.pressFillFade, "count": ListCurve.none]
        motion.instantAppears = [Self.pressFillTag]
        motion.appearScales = ["pin": 0.6]
        motion.crossfades = ["line", "line2"]
        motion.selection = .none
        // A scroll to a row: `theme.motion.smooth`'s animator, as the UIKit list's `scrollTo` and `reveal`.
        motion.scroll = ListSpring(response: 0.35, dampingFraction: 1)
        // The lift's shadow follows the lifted row's rounded corners (the system preview's).
        motion.liftShadow.radius = WorkspacesMetalPresenter.liftCorner
        return motion
    }

    /// `shaders`: the launch's compiled shaders (`WorkspacesListShaders`); nil: the list compiles its own.
    func makeView(shaders: WorkspacesListShaders? = nil) -> WorkspacesMetalContainerView {
        let container = WorkspacesMetalContainerView()
        self.container = container
        container.accessibilityIdentifier = "workspaces.metal"
        presenter.hostsSpinners = true
        presenter.pendingSpoken = { [weak self] id in self?.spokenContent(id) }
        guard let list = MetalListView(presenter: presenter, motion: Self.motion,
                                       pipelines: shaders?.pipelines ?? ListPipelineCache()) else {
            metalListLog.error("no Metal device: the Metal Workspaces list draws nothing")
            return container
        }
        // The builder reads the rows drawn from the engine, holding no copy of them of its own (an edit writes them).
        snapshots.drawnSections = { [weak list] in list?.engine.snapshot.sections ?? [] }
        container.install(list)
        animations.install(in: list)
        list.accessibilityIdentifier = "workspaces.list"
        list.accessibilityListLabel = String(localized: "mobile.workspaces.title", defaultValue: "Workspaces", bundle: .module)
        list.surface.backgroundColor = nil
        list.backgroundColor = .clear
        list.engine.dragDelegate = self
        // The UIKit list's drag: rows hold still, a line shows the place (`WorkspacesMetalController+DropLine.swift`).
        list.engine.dragKeepsSlots = true
        // The cells' own animations of a changed value, a Mac's change too (`+PartMotion.swift`).
        list.engine.partMotion = { old, new in Self.partMotion(old, new) }
        // Its own slot keeps the row, dimmed, as the UICollectionView keeps its drag source's cell (0.5, measured
        // against the row before the lift in the parity run's video at 69ac7ef7).
        list.engine.dragSourceOpacity = 0.5
        // Its autoscroll: bands inside the insets (the composer's top is the visible bottom), fitted from the UIKit
        // list's frames (`ListAutoscrollBand.collectionView`).
        list.engine.autoscrollBand = .collectionView
        list.engine.overscan = 1
        // The hosted spinners and live text move with their rows: each scroll step draws in its own turn and every
        // frame goes with the commit that places those views, as a UICollectionView's cells and their subviews do.
        list.drawsOnScroll = true
        list.surface.presentsWithTransaction = true
        // The top inset is UIKit's, as the UICollectionView list's: the navigation bar's scroll-edge look and its
        // search drawer (the pull that reveals it, the field over an empty list) follow the list.
        list.usesSystemInsets = true
        #if DEBUG
        openTrace.watch(list)
        #endif
        PullDownSearchLists.register(list.scrollView) { [weak self] in self?.showsNoRows ?? true }
        list.onSelect = { [weak self] id in self?.tapped(id) }
        list.contextMenu = { [weak self] id in self?.menu(for: id) }
        list.previewOverlays = { [weak self, weak list] row in
            guard let self, let list else { return [] }
            let font = self.presenter.type(list.engine.appearance.contentSizeCategory).subheadline
            return WorkspacesMetalAnimations.previewViews(for: row, lineFont: font, reducedMotion: list.engine.motion.reduced)
        }
        list.onAccessibilityAction = { [weak self] id, name in self?.accessibilityAction(id, name) }
        list.scrollView.keyboardDismissMode = .onDrag
        list.scrollView.panGestureRecognizer.addTarget(self, action: #selector(panned(_:)))
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.05
        press.cancelsTouchesInView = false
        press.delegate = self
        list.scrollView.addGestureRecognizer(press)
        installHoldPress(on: list)
        installSwipe(on: list)
        watchTextSize(on: list)
        // The renderer is the scroll view's delegate: the pull and an open swipe read its offset here.
        offsetObservation = list.scrollView.observe(\.contentOffset, options: []) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.offsetChanged() }
        }
        // The rows went: the drawer opens, as over the UICollectionView list's empty screen. The rows came, over a
        // list that was empty as the screen came up: the drawer tucks then. The engine sets the content size as it
        // lays the list out, a frame after the apply.
        sizeObservation = list.scrollView.observe(\.contentSize, options: [.old, .new]) { [weak self] scroll, change in
            guard let old = change.oldValue, let new = change.newValue, new.height != old.height else { return }
            MainActor.assumeIsolated {
                #if DEBUG
                self?.openTrace.note("size \(Int(old.height))->\(Int(new.height))")
                #endif
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated {
                        if new.height < old.height { PullDownSearchLists.revealIfShort(scroll) }
                        PullDownSearchLists.contentChanged(scroll)
                    }
                }
            }
        }
        let drawn = list.surface.onFrame
        list.surface.onFrame = { [weak self] frame in
            drawn?(frame)
            MainActor.assumeIsolated { self?.frameDrawn(frame) }
        }
        container.onInsetsChange = { [weak self] in self?.applyInsets() }
        container.onWindowChange = { [weak self] in self?.applyInsets() }
        observeKeyboard()
        observeClock()
        #if DEBUG
        WorkspacesMetalBenchSurface.register(self)
        WorkspacesMetalDragHoldProbe.shared.install()
        list.surface.onTimed = { name, start, ms in WorkspacesMetalDragHoldProbe.shared.record(name, start: start, ms: ms) }
        #endif
        return container
    }

    // MARK: Models in

    func update(model: WorkspacesListModel, actions: WorkspacesCollectionActions, metal: WorkspacesMetalActions,
                animated: Bool, membershipKey: Int) {
        self.actions = actions
        self.metal = metal
        configureRefresh(actions.refresh != nil)
        if let previous = self.membershipKey, previous != membershipKey { pendingAnimated = true }
        self.membershipKey = membershipKey
        if animated { pendingAnimated = true }
        // The renderer draws only the rows on screen, so it holds every page: a model of some pages is traded for
        // the whole list's (the owner shows every page from then on). Rows away from the screen stay `pending`.
        var model = model
        if model.hasMore || (model.pageWindow?.lowerBound ?? 0) > 0,
           let whole = timed("ws.metal.wholeModel", { actions.modelForPages?(0..<WorkspacesListPages.wholeListPages) }) {
            model = whole
        }
        // A model updated from the one shown (or from the one already waiting), with the same sections: only its
        // changed items convert and draw again (`show(changed:)`). Anything else compares the whole list.
        let base = pending?.version ?? shownVersion
        if let from = model.patchedFrom, from == base, pending == nil || pendingItems != nil {
            pendingItems = (pendingItems ?? []).union(model.patchedItems)
            pendingMoves.formUnion(model.patchedMoves)
        } else {
            pendingItems = nil
            pendingMoves = []
        }
        pending = model
        let firstRows = !showedRows && model.items.contains { $0.value.isRow }
        if firstRows || (shownSections.isEmpty && !model.sections.isEmpty) {
            // The list's first rows show in the update that brought them (as the UIKit list's): drawn now, with this
            // turn's commit, under the drawer that commit shows, not at the next display-link tick. After a model of
            // loading placeholders too (a Mac still linking): the n5000 open at f56475fc applied the rows at the end of
            // the turn and drew them four refreshes later, under the drawer.
            if firstRows { showedRows = true }
            applyPending()
            list?.drawWithCommit()
            return
        }
        guard !applyScheduled else { return }
        applyScheduled = true
        // Every write of this run-loop turn (a burst from the Mac) becomes one apply.
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated { self?.applyPending() }
        }
    }

    /// The order shown is no model's (a drop the list made itself): the next model is compared whole, never
    /// patched from it.
    func forgetShownModel() {
        shownVersion = -1
        pendingItems = nil
        pendingMoves = []
    }

    func applyPending() {
        applyScheduled = false
        if holdsForRowDrag() { return }
        guard let next = pending else { return }
        if holdsForFastScroll(next) {
            watchForSlow()
            return
        }
        stopWatchingForSlow()
        pending = nil
        lastModel = next
        var animated = pendingAnimated && list?.window != nil && !shownSections.isEmpty
        pendingAnimated = false
        if UIAccessibility.isReduceMotionEnabled { animated = false }
        let scrolling = isScrolling()
        if animated, scrolling {
            // Never animated under a moving list: the change shows at once.
            animated = false
            rules.unanimatedWhileScrolling += 1
        }
        applyCount += 1
        let changed = pendingItems
        let moved = !pendingMoves.isEmpty
        let movedIDs = pendingMoves
        pendingItems = nil
        pendingMoves = []
        items = next.items
        // A held order: the model has moved on from the order shown, so its whole order is the target.
        let held = rules.deferredSections != nil
        let reorder = next.sections != shownSections && !shownSections.isEmpty && Self.sameRows(shownSections, next.sections)
        if reorder, scrolling {
            // A live reorder under a moving list waits for rest; the rows' contents change in place meanwhile.
            rules.deferredSections = next.sections
            rules.deferredReorders += 1
            watchForRest()
            show(animated: false, changed: held ? nil : changed, moved: false)
            shownVersion = next.version
            return
        }
        rules.deferredSections = nil
        if reorder, isAtRestAtTop() {
            // At the top, at rest: a row moving to the top slides there.
            animated = !UIAccessibility.isReduceMotionEnabled
        }
        if animated, rowsAboveReaderChange(to: next.sections) {
            // Nothing of the change is on screen to animate: it shows at once, the row being read kept in place.
            animated = false
            rules.unanimatedAboveReader += 1
        }
        if animated { animatedApplyCount += 1 }
        // Shown at once: the row being read, or the next row of the screen still listed, stays where it is, as the
        // UIKit list's `readingAnchor` and `restore`. The engine keeps the first row under the bars, and with that row
        // gone keeps the offset: every row on screen moved up by the rows that went, and the folds after it showed at
        // once where the UIKit list's animate (the list bench's n50 collapse at 8df3ff14).
        let reading = animated ? [] : readingAnchor()
        let before = shownSections
        shownSections = next.sections
        show(animated: animated, changed: held ? nil : changed, moved: held || moved, from: held ? nil : before)
        restore(reading, excluding: movedIDs)
        shownVersion = next.version
    }

    /// Draws `shownSections` and `items`. `changed`: the only items that differ from the ones shown (a patched
    /// model), `moved`: and some of them moved. Without moves those rows alone convert and draw again, found by id
    /// (`MetalListView.update(rows:)`); with moves and the sections shown before (`from`), the rows the sections differ
    /// by come and go as an edit (`snapshots.edit`, `MetalListView.apply(_ edit:)`), the rest of the list untouched;
    /// failing that the sections are rebuilt from the ids, the rest of the rows reused as converted; without `changed`
    /// every item is compared.
    func show(animated: Bool, changed: Set<String>? = nil, moved: Bool = false, from before: [ListSectionIDs]? = nil) {
        guard let list else { return }
        let now = SurfaceMinuteClock.workspaces.now
        if let changed, !moved,
           let rows = timed("ws.metal.patch", { snapshots.patch(changed, items: items, now: now) }),
           rows.isEmpty || timed("ws.metal.update", { list.update(rows: rows, animated: animated) }) {
            count("ws.metal.patched")
            timed("ws.metal.select") { updateSelection(changed) }
            if changed.contains(where: { items[$0].map(WorkspacesMetalSnapshotBuilder.isHosted) == true }) {
                timed("ws.metal.hosted") { updateHosted() }
            }
            realizeNearRows()
            return
        }
        snapshots.window = nearWindow()
        #if DEBUG
        let rowsBefore = (snapshotted: snapshots.rowsSnapshotted, applied: list.engine.counters.rowsApplied,
                          indexed: list.engine.counters.rowsIndexed)
        defer {
            // What the change cost in rows: those the snapshot looked at, and those the engine wrote and indexed.
            ListApplyProbe.shared.count("ws.metal.rowsSnapshotted", snapshots.rowsSnapshotted - rowsBefore.snapshotted)
            ListApplyProbe.shared.count("ws.metal.rowsApplied", list.engine.counters.rowsApplied - rowsBefore.applied)
            ListApplyProbe.shared.count("ws.metal.rowsIndexed", list.engine.counters.rowsIndexed - rowsBefore.indexed)
        }
        #endif
        if let changed, moved, let before, drawsSections(before),
           let edit = timed("ws.metal.snap", {
               snapshots.edit(from: before, to: shownSections, items: items, now: now, changed: changed,
                              shown: { list.engine.index(of: $0) != nil })
           }),
           timed("ws.metal.apply", { list.apply(edit, animated: animated) }) {
            count("ws.metal.edit")
            timed("ws.metal.select") { updateSelection(changed) }
            if changed.contains(where: { items[$0].map(WorkspacesMetalSnapshotBuilder.isHosted) == true })
                || hosted.keys.contains(where: { items[$0] == nil }) {
                timed("ws.metal.hosted") { updateHosted() }
            }
            realizeNearRows()
            return
        }
        count(changed == nil ? "ws.metal.whole" : "ws.metal.moved")
        let snapshot = timed("ws.metal.snap") { snapshots.snapshot(shownSections, items: items, now: now, changed: changed) }
        timed("ws.metal.apply") { list.apply(snapshot, animated: animated) }
        timed("ws.metal.select") { updateSelection(changed) }
        // The SwiftUI items over the list: measured again when one of them may have changed, came or went.
        if changed.map({ ids in ids.contains { items[$0].map(WorkspacesMetalSnapshotBuilder.isHosted) == true }
                                || hosted.keys.contains { items[$0] == nil } }) ?? true {
            timed("ws.metal.hosted") { updateHosted() }
        }
        realizeNearRows()
    }

    /// Whether the engine draws `sections`' rows (by section, its id and row count): an edit from them fits it. The
    /// engine's sections are read here alone, so nothing holds them when the edit writes them.
    private func drawsSections(_ sections: [ListSectionIDs]) -> Bool {
        guard let drawn = list?.engine.snapshot.sections, drawn.count == sections.count else { return false }
        return zip(drawn, sections).allSatisfy { $0.id == $1.id && $0.rows.count == $1.items.count }
    }

    /// The engine's selection from the items' `isSelected`: of `ids` only (the rest kept), or of every item.
    private func updateSelection(_ ids: Set<String>?) {
        guard let list else { return }
        var selected: Set<String>
        if let ids {
            // A row that went is no longer selected (the selection is a row or two: each looked up).
            selected = list.engine.selection.filter { items[$0] != nil }
            for id in ids {
                if case let .row(model)? = items[id], model.isSelected { selected.insert(id) } else { selected.remove(id) }
            }
        } else {
            selected = Set(items.compactMap { id, item -> String? in
                if case let .row(model) = item, model.isSelected { return id }
                return nil
            })
        }
        if selected != list.engine.selection { list.setSelection(selected, animated: false) }
    }

    /// A named step of an update, timed for the list bench (`ListApplyProbe`, DEBUG).
    func timed<T>(_ name: String, _ body: () -> T) -> T {
        #if DEBUG
        return holdSpan(name) { ListApplyProbe.shared.phase(name, body) }
        #else
        return body()
        #endif
    }

    private func count(_ name: String) {
        #if DEBUG
        ListApplyProbe.shared.count(name)
        #endif
    }

    func shownItemIDs(inSection section: String) -> [String] {
        shownSections.first { $0.id == section }?.items ?? []
    }

    // MARK: The minute

    /// A row's time reads the minute clock: a tick draws the rows again (only their times change).
    private func observeClock() {
        withObservationTracking {
            _ = SurfaceMinuteClock.workspaces.now
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.shownSections.isEmpty, self.rowDrag == nil { self.minuteTurned() }
                self.observeClock()
            }
        }
    }

    /// The rows whose time changed draw again, by id; a list that cannot take them by id shows whole.
    private func minuteTurned() {
        guard let list else { return }
        let now = SurfaceMinuteClock.workspaces.now
        let rows = timed("ws.metal.minute") { snapshots.minuteTurned(items: items, now: now) }
        guard !rows.isEmpty else { return }
        if !timed("ws.metal.update", { list.update(rows: rows, animated: false) }) { show(animated: false) }
    }

    // MARK: Insets

    func setBottomRoom(_ room: CGFloat) {
        guard abs(room - bottomRoom) > 0.25 else { return }
        bottomRoom = room
        applyInsets()
    }

    func setBannerInset(_ inset: CGFloat) {
        guard abs(inset - bannerInset) > 0.25 else { return }
        bannerInset = inset
        applyInsets()
    }

    private func observeKeyboard() {
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        let hides = note.name == UIResponder.keyboardWillHideNotification
        keyboardEnd = hides ? nil : (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        applyInsets()
    }

    /// The docked keyboard's height over the list's bottom, less the safe area it covers.
    private func keyboardOverlap() -> CGFloat {
        guard let end = keyboardEnd, let container, let window = container.window else { return 0 }
        let frame = window.convert(end, from: window.screen.coordinateSpace)
        guard frame.height > 0, frame.minY < window.bounds.maxY - 0.5, frame.maxY >= window.bounds.maxY - 1 else { return 0 }
        let bottom = container.convert(container.bounds, to: window).maxY
        return max(0, bottom - frame.minY - container.safeAreaInsets.bottom)
    }

    /// The list runs under the bars (its screen ignores the safe area): its rows start under the top bar (UIKit's
    /// inset, `usesSystemInsets`) and the banner, and end above the tab bar and the New Task button (or the keyboard).
    func applyInsets() {
        guard let container, let list else { return }
        #if DEBUG
        openTrace.note("insets")
        #endif
        // The list's first width (or a new one): the SwiftUI items over it are measured in this layout pass, so the
        // rows under them have their heights before the first frame, not a frame later.
        if list.bounds.width > 0, list.bounds.width != hostedWidth, !hosted.isEmpty { updateHosted() }
        let bottom = Double(container.safeAreaInsets.bottom + max(bottomRoom, keyboardOverlap()))
        let engine = list.engine
        if abs(list.extraTopInset - Double(bannerInset)) > 0.25 { list.extraTopInset = Double(bannerInset) }
        guard abs(engine.contentInsetBottom - bottom) > 0.25 else { return }
        engine.contentInsetBottom = bottom
        list.scrollView.verticalScrollIndicatorInsets = UIEdgeInsets(top: bannerInset, left: 0,
                                                                     bottom: max(0, CGFloat(bottom) - container.safeAreaInsets.bottom),
                                                                     right: 0)
        list.setNeedsRedraw()
    }

    var visibleBottom: CGFloat {
        guard let list else { return .infinity }
        return list.bounds.height - CGFloat(list.engine.contentInsetBottom)
    }

    // MARK: Pull to refresh

    private func configureRefresh(_ wanted: Bool) {
        guard let list else { return }
        if wanted, pullToRefresh == nil {
            pullToRefresh = ListPullToRefresh(scrollView: list.scrollView) { [weak self] in
                await self?.actions?.refresh?()
            }
        } else if !wanted, let refresh = pullToRefresh {
            refresh.detach()
            pullToRefresh = nil
        }
    }

    private func offsetChanged() {
        #if DEBUG
        openTrace.note("offset")
        #endif
        // The search drawer's tuck at open settles in the collapse's own turn (`PullDownSearchLists.tuck`), and that
        // frame shows with the commit that collapses the drawer.
        if let list, PullDownSearchLists.offsetChanged(list.scrollView) { list.drawWithCommit() }
        noteScrollStep()
        realizeNearRows()
        pullToRefresh?.scrolled()
        if swipe != nil, list?.scrollView.isDragging == true { closeSwipe(animated: true) }
    }

    // MARK: Taps, the press fill, menus, VoiceOver

    private func tapped(_ id: String) {
        if swipe != nil {
            closeSwipe(animated: true)
            return
        }
        guard let item = items[id] else { return }
        if case .group = item { showTapPress(id) }
        metal?.tap(id, item)
    }

    @objc private func pressed(_ gesture: UILongPressGestureRecognizer) {
        guard let list else { return }
        switch gesture.state {
        case .began:
            guard swipe == nil, let row = list.engine.row(at: gesture.location(in: list)), let item = items[row.id] else { return }
            switch item {
            case .row, .group:
                pressedID = row.id
                showPress(row.id)
                metal?.pressBegan(row.id, item)
            default:
                break
            }
        case .changed:
            if list.engine.isDragging { clearPress() }
        default:
            if let pressedID { lastPressEnd = (pressedID, CACurrentMediaTime()) }
            clearPress()
        }
    }

    func clearPress() {
        guard pressedID != nil, let list else { return }
        pressedID = nil
        showPress(nil)
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .began else { return }
        clearPress()
        actions?.scrollBegan?()
    }

    private func menu(for id: String) -> UIMenu? {
        // Any press goes as the menu is built but the hold's own, set just before (`menuHold`), which goes at the lift.
        if holdPress.rowID == nil || pressedID != holdPress.rowID { clearPress() }
        guard let item = items[id], let section = shownSections.first(where: { $0.items.contains(id) })?.id else { return nil }
        #if DEBUG
        return WorkspacesMetalDragHoldProbe.shared.timed("menu") { actions?.menu(section, item) }
        #else
        return actions?.menu(section, item)
        #endif
    }

    private func accessibilityAction(_ id: String, _ name: String) {
        guard let item = items[id] else { return }
        metal?.accessibility(id, item, name)
    }

    // MARK: SwiftUI items over the list

    /// Mac lines, the all-asleep note and the loading placeholders: the owner's SwiftUI views (`actions.content`)
    /// over the rows that keep their room, measured at the list's width.
    func updateHosted() {
        guard let list, let actions else { return }
        var changed = false
        var keep: Set<String> = []
        let width = list.bounds.width
        for (id, item) in items where WorkspacesMetalSnapshotBuilder.isHosted(item) {
            keep.insert(id)
            // The same item at the same width: its view and height stand (as the UIKit list reconfigures only the
            // cells whose items changed). Measuring a SwiftUI view again is most of a whole update's time.
            if hosted[id] != nil, hostedItems[id] == item, hostedWidth == width, width > 0,
               hostedTextSize == list.traitCollection.preferredContentSizeCategory { continue }
            let view = Self.sized(actions.content(id, item), list.traitCollection.preferredContentSizeCategory)
            let host: UIHostingController<AnyView>
            if let known = hosted[id] {
                host = known
                host.rootView = view
            } else {
                host = UIHostingController(rootView: view)
                host.view.backgroundColor = .clear
                host.view.isHidden = true
                list.scrollView.addSubview(host.view)
                hosted[id] = host
            }
            guard width > 0 else { continue }
            hostedItems[id] = item
            hostedMeasures += 1
            let margins = WorkspacesListController.margins(item)
            let fitted = host.sizeThatFits(in: CGSize(width: width - margins.leading - margins.trailing, height: .greatestFiniteMagnitude))
            let height = Double(ceil(fitted.height + margins.top + margins.bottom))
            if snapshots.hostedHeights[id] != height {
                snapshots.hostedHeights[id] = height
                changed = true
            }
        }
        for (id, host) in hosted where !keep.contains(id) {
            host.view.removeFromSuperview()
            hosted[id] = nil
            hostedItems[id] = nil
            snapshots.hostedHeights[id] = nil
        }
        if width > 0 {
            hostedWidth = width
            hostedTextSize = list.traitCollection.preferredContentSizeCategory
        }
        if changed {
            list.apply(snapshots.snapshot(shownSections, items: items, now: SurfaceMinuteClock.workspaces.now), animated: false)
        }
        positionHosted(list.engine.lastFrame)
    }

    private func frameDrawn(_ frame: ListFrame) {
        #if DEBUG
        if ListApplyProbe.shared.keepsFrameSteps, let list {
            let stats = list.surface.stats
            ListApplyProbe.shared.record("metal.frame", ms: stats.lastCpuMs)
            for (name, ms) in stats.lastSteps.named where ms >= 0.05 { ListApplyProbe.shared.record("metal.\(name)", ms: ms) }
        }
        frameWhy.drawn(frame)
        openTrace.drawn(frame)
        if let list {
            let stats = list.surface.stats
            WorkspacesMetalDragHoldProbe.shared.drawn(steps: stats.lastSteps, cpuMs: stats.lastCpuMs,
                                                      dragging: list.engine.isDragging)
        }
        #endif
        releaseTapPress()
        holdSpan("realizeNearRows") { realizeNearRows() }
        if let list {
            holdSpan("animations.place") {
                animations.place(frame, lineFont: presenter.type(list.engine.appearance.contentSizeCategory).subheadline)
            }
        }
        holdSpan("positionHosted") { positionHosted(frame) }
        swipeFrameDrawn(frame)
        runScrollCompletions()
    }

    /// Each hosted view at its row as drawn this frame (its spring included), in the scroll view's content.
    private func positionHosted(_ frame: ListFrame) {
        guard !hosted.isEmpty, let list else { return }
        var placed: Set<String> = []
        let offset = list.scrollView.contentOffset.y
        for row in frame.rows where row.index != nil {
            guard let host = hosted[row.id], let item = items[row.id],
                  let content = row.row?.content(as: WorkspacesMetalContent.self) else { continue }
            let margins = WorkspacesListController.margins(item)
            let top = row.origin.y + CGFloat(content.spacingAbove) + margins.top + offset
            let height = row.frame.height - CGFloat(content.spacingAbove) - margins.top - margins.bottom
            host.view.frame = CGRect(x: margins.leading, y: top, width: list.bounds.width - margins.leading - margins.trailing,
                                     height: max(0, height))
            host.view.alpha = row.opacity
            host.view.isHidden = false
            placed.insert(row.id)
        }
        for (id, host) in hosted where !placed.contains(id) { host.view.isHidden = true }
    }

    /// Where an item's content is drawn now, in `view`'s space.
    func rowFrame(_ itemID: String, in view: UIView) -> CGRect? {
        guard let list, list.window != nil, let item = items[itemID],
              let row = list.engine.lastFrame.rows.first(where: { $0.id == itemID && $0.index != nil }) else { return nil }
        let margins = WorkspacesListController.margins(item)
        let spacing = CGFloat(row.row?.content(as: WorkspacesMetalContent.self)?.spacingAbove ?? 0)
        let frame = row.frame.inset(by: UIEdgeInsets(top: margins.top + spacing, left: margins.leading, bottom: margins.bottom, right: margins.trailing))
        return list.convert(frame, to: view)
    }
}

extension WorkspacesMetalController: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let pan = gestureRecognizer as? UIPanGestureRecognizer, pan.name == RowSwipeActions.panName { return swipeShouldBegin(pan) }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

#endif
