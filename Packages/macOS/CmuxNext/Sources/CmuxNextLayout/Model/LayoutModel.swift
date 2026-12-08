public import Foundation
public import Observation
public import CmuxNextDesign
import CmuxNextCompat

/// Input and output of the layout engine for one workspace.
///
/// The App mirrors daemon state into it with `apply(screens:)` and handles
/// `LayoutIntent`s from `intentHandler`. Local gestures update the tree
/// optimistically so drags track the pointer before the daemon echoes them.
/// Each gesture carries a `LayoutTransactionID`; its local value overrides
/// incoming snapshots until the App settles the transaction (the daemon
/// accepted the command, so the next snapshot wins) or rejects it (the last
/// daemon value is restored at once). No snapshot-counting heuristics.
@Observable
@MainActor
public final class LayoutModel {
    /// Screens of the workspace, in daemon order.
    public private(set) var screens: [LayoutScreen]
    /// The screen shown. Client-local.
    public private(set) var activeScreenID: ScreenID?
    /// The focused pane. Client-local; drives the focus ring and column reveal.
    public private(set) var focusedPane: PaneID?
    /// Pins `layout.fadeInactivePanes` (tests, the demo); nil follows cmux.json.
    public var dimsInactivePanesOverride: Bool?
    /// Dims panes other than the focused one (cmux.json `layout.fadeInactivePanes`): the
    /// override, else the live setting while `followsDesignMetrics` is on, else off. Setting it pins it.
    public var dimsInactivePanes: Bool {
        get { dimsInactivePanesOverride ?? (followsDesignMetrics ? DesignSettings.shared.fadeInactivePanes : false) }
        set { dimsInactivePanesOverride = newValue }
    }
    /// Pins the column centering mode (tests, the demo); nil follows
    /// cmux.json `layout.centerFocusedColumn` through `DesignSettings`.
    public var centerFocusedColumnOverride: CenterFocusedColumn?
    /// Pins the width of new columns (tests, the demo); nil follows cmux.json
    /// `layout.defaultColumnWidth` (see `defaultColumnWidth`).
    public var defaultColumnWidthOverride: Double?
    /// Pins `layout.newColumnWidth` (tests, the demo).
    public var newColumnWidthModeOverride: NewColumnWidthMode?
    /// Pins `layout.splitSizing` (tests, the demo).
    public var splitSizingOverride: SplitSizing?
    /// Pins the strip scrollbar mode (tests, the demo); nil follows
    /// cmux.json `layout.stripScrollbar`.
    public var stripScrollbarOverride: StripScrollbarMode?
    /// The daemon serves edge-docks-v1: drops on a screen's top or bottom
    /// edge band open a dock (DropZoneGeometry.dockTarget).
    public var acceptsEdgeDockDrops = false
    /// The daemon serves `rows-v1`: row heights and new rows may be sent.
    /// Without it no row op leaves the model (plans/cmux-next/rows.md).
    public var acceptsRowOps = false
    public var atomicCloseSizing = false
    /// Pins `layout.rows` (tests, the demo); nil follows cmux.json.
    public var rowsEnabledOverride: Bool?
    /// Pins `layout.focusFollowsMouse` (tests, the demo); nil follows cmux.json.
    public var focusFollowsMouseOverride: Bool?
    /// Hovering or scrolling over a pane focuses it (cmux.json `layout.focusFollowsMouse`):
    /// the override, else the live setting while `followsDesignMetrics` is on, else off.
    public var focusFollowsMouse: Bool {
        focusFollowsMouseOverride ?? (followsDesignMetrics ? DesignSettings.shared.focusFollowsMouse : false)
    }
    /// Pins `layout.scrollModifier` (tests, the demo); nil follows cmux.json.
    public var scrollModifierOverride: LayoutScrollModifier?
    /// Which scroll moves the layout (cmux.json `layout.scrollModifier`, `LayoutRootView+Scroll`):
    /// the override, else the live setting while `followsDesignMetrics` is on, else `.command`.
    public var scrollModifier: LayoutScrollModifier {
        scrollModifierOverride ?? (followsDesignMetrics ? DesignSettings.shared.layoutScrollModifier : .command)
    }
    /// Pins `layout.pagesHandleCommandScroll` (tests, the demo); nil follows cmux.json.
    public var pagesHandleCommandScrollOverride: Bool?
    /// A web page that cancels Command + wheel keeps a Command scroll that starts over it (Figma and
    /// Excalidraw zoom with it); the layout moves the columns otherwise (cmux.json
    /// `layout.pagesHandleCommandScroll`, `LayoutRootView+PageScroll`): the override, else the live
    /// setting while `followsDesignMetrics` is on, else on.
    public var pagesHandleCommandScroll: Bool {
        pagesHandleCommandScrollOverride ?? (followsDesignMetrics ? DesignSettings.shared.pagesHandleCommandScroll : true)
    }
    /// Column centering mode: the override, else the live setting
    /// while `followsDesignMetrics` is on, else `.never`.
    public var centerFocusedColumn: CenterFocusedColumn {
        centerFocusedColumnOverride ?? (followsDesignMetrics ? DesignSettings.shared.centerFocusedColumn : .never)
    }
    /// What moved the focus last; the column scroll never centers a click.
    @ObservationIgnored public private(set) var lastFocusSource: ColumnFocusSource = .programmatic
    /// The focused pane earned its ring: the last focus move was the person's keys. A click, a
    /// scroll, Escape (``dismissFocusRing()``) or a move nobody keyed (an agent, the CLI, a new
    /// pane) takes it away. Observed, unlike `lastFocusSource`, so a click on the pane that already
    /// has focus clears its ring at once instead of at the next unrelated chrome pass (Leo
    /// 2026-11-06: "i need the freaking focus ring to STOP FIRING SO OFTEN AND TO BE ABLE TO CANCEL IT").
    public private(set) var focusRingEarned = false
    /// Layout knobs that are not design tokens (minimum pane extent, drop
    /// zones, dimming). Its token fields are ignored while
    /// `followsDesignMetrics` is on.
    public var baseStyle = LayoutStyle()
    /// Takes column gap, divider, and corner radius from the live `Metrics`
    /// (density and cmux.json overrides). Turn off to pin `baseStyle` exactly.
    public var followsDesignMetrics = true
    /// The resolved style the views lay out with. Observation-tracked on both
    /// this model and the design settings it reads, so a density or metric
    /// override change relayouts every screen live.
    ///
    /// Resolved once per settings change, not per read (I7): the views read
    /// it many times per frame, and `applyingDesignMetrics` reads about 30
    /// settings. The cache keys on this model's inputs; a change of any
    /// design setting it read drops it (`designStyleDidChange`).
    public var style: LayoutStyle {
        let key = StyleKey(base: baseStyle, follows: followsDesignMetrics, rows: rowsEnabledOverride)
        guard followsDesignMetrics else { return key.resolved(design: baseStyle) }
        _ = designStyleGeneration
        if let cachedStyle, cachedStyle.key == key { return cachedStyle.value }
        let design: LayoutStyle
        if styleTracking != nil {
            // A tracking is live: it already watches every setting this reads.
            design = baseStyle.applyingDesignMetrics()
        } else {
            let tracked = CancellableTracking.track {
                baseStyle.applyingDesignMetrics()
            } onChange: { [weak self] in
                // A will-set: the new value is not stored yet. Drop the cache
                // at once (a read after the write resolves again), and once
                // more after the write, with the bump that wakes the views (a
                // read between the will-set and the write cached the old value).
                if Thread.isMainThread { MainActor.assumeIsolated { self?.cachedStyle = nil } } // main-proof: checked on this line
                Task { @MainActor in self?.designStyleDidChange() }
            }
            design = tracked.value
            styleTracking = tracked.registration.held
        }
        let value = key.resolved(design: design)
        cachedStyle = (key, value)
        return value
    }

    private struct StyleKey: Equatable {
        var base: LayoutStyle
        var follows: Bool
        var rows: Bool?
        func resolved(design: LayoutStyle) -> LayoutStyle {
            var style = design
            if let rows { style.rowsEnabled = rows }
            return style
        }
    }

    @ObservationIgnored private var cachedStyle: (key: StyleKey, value: LayoutStyle)?
    /// Bumped when a design setting `style` read changed: readers of
    /// `style` observe it.
    private var designStyleGeneration = 0

    /// One tracking of the design settings is live at a time; it ends with the model.
    @ObservationIgnored private var styleTracking: CancellableTracking.Held?

    private func designStyleDidChange() {
        styleTracking = nil
        cachedStyle = nil
        designStyleGeneration &+= 1
    }

    /// Panes that need attention (an unread notification), with the mark
    /// the overlay draws. Set by the App from daemon unread state.
    public var attention: [PaneID: AttentionMark] = [:]
    /// Panes whose mark went because the person went into the pane (a focus, a click, a key, an open):
    /// their ring blinks out, as cmux classic's dismiss flash did. A pane stays in it until it rings
    /// again, so a later pass cannot turn the blink into a fade (``setAttention(_:readByEntry:)``).
    public var attentionReadByEntry: Set<PaneID> = []
    /// The layout just came on screen (a workspace switch): its rings wait for the frame that shows its content, so no
    /// ring draws on the overlay before the workspace it belongs to (cmux#46908). The App lets them go after that commit.
    /// The marks stay meanwhile: a ring read by the switch starts its dismiss blink, which shows once the hold ends.
    public var holdsAttentionUntilShown = false {
        didSet { if holdsAttentionUntilShown != oldValue { attentionWhileHeld = holdsAttentionUntilShown ? attention : [:] } }
    }
    /// The rings a held layout's chrome takes (``holdsAttentionUntilShown``): the App's newest marks, and a ring read
    /// by going in during the hold (the switch's own entry), kept so its dismiss blink plays once the hold ends. It
    /// follows the marks, not the chrome's parked state: a pane that rang while its workspace was parked has its ring
    /// on the chrome before the switch reads it, or the ring never shows at all (cmux#56125).
    public internal(set) var attentionWhileHeld: [PaneID: AttentionMark] = [:]
    /// Which hold a release lets go (``LayoutRootView/releaseHeldAttention(after:)``): a newer hold or a park voids an older one.
    @ObservationIgnored var attentionHold: UInt64 = 0
    /// Reads the ringing `pane` the person just went into (the focus entered it, or a click with `true`),
    /// when they look at this layout and the policy reads its ring so; true when it did
    /// (``enterAttention(_:click:)``). Set by the App.
    @ObservationIgnored public var readsAttentionOnEntry: (PaneID, Bool) -> Bool = { _, _ in false }
    /// The ring generation of each pane the focus entered (``enterAttention(_:click:)``): its ring stays out
    /// while the read is on its way, and comes back only with a newer one.
    @ObservationIgnored var enteredAttention: [PaneID: UInt64] = [:]
    /// The App's marks as last set (``setAttention(_:readByEntry:)``), before the entered rings are left out.
    @ObservationIgnored public internal(set) var attentionMarks: [PaneID: AttentionMark] = [:]

    /// Panes whose frame currently intersects the visible viewport of the
    /// active screen. Hosted views stay alive while not visible; use this to
    /// pause rendering or release attach geometry for occluded panes.
    public private(set) var visiblePanes: Set<PaneID> = []

    /// `visiblePanes` plus panes within one viewport width of the viewport
    /// on the active screen (architecture.md 4). Keep their content alive
    /// (paused) so scrolling back shows it with no blank frames; release
    /// content of panes outside this set like hidden tabs.
    public private(set) var keepAlivePanes: Set<PaneID> = []

    /// True while a divider or column drag is in progress.
    public private(set) var isGestureActive = false

    /// The latest one-shot "center this column" request. The view scrolls the column to the viewport center
    /// once per request; `sequence` distinguishes repeats of the same pane.
    public private(set) var centerRequest: ColumnCenterRequest?

    /// The latest one-shot "show this column" request (``revealColumn(containing:)``). The view applies it
    /// once the pane's column is in the strip, which may be a later snapshot than the request's.
    public private(set) var revealRequest: ColumnCenterRequest?

    /// Screens shown as a canvas, by screen (plans/cmux-next/canvas-layout.md). Client-local, like
    /// the strip scroll: the daemon keeps the screen's tree, and this its free-placed presentation.
    public internal(set) var canvases: [ScreenID: CanvasScreen] = [:]
    /// Each canvas screen's viewport, reported by its view: fitting and revealing read it.
    @ObservationIgnored var canvasViewports: [ScreenID: CGSize] = [:]

    /// Receives every intent. Set by the App.
    @ObservationIgnored public var intentHandler: (@MainActor (LayoutIntent) -> Void)?

    @ObservationIgnored var splitOverrides: [SplitID: GestureOverride] = [:]
    /// Panes a pending close hides from the shown screens (`showPaneClose`).
    @ObservationIgnored var paneCloses: [PaneID: PaneCloseHold] = [:]
    /// The last pending close's order (`PaneCloseHold.sequence`).
    @ObservationIgnored var paneCloseSequence = 0
    /// Stand-in close focus deferral so `FocusCoordinator` remains the sole owner of entry side effects.
    @ObservationIgnored public var closeFocus = CloseFocusDeferral()
    /// Even ratios and fit-screen widths of landed closes not yet sent; nesting depths while emitting sizing intents.
    @ObservationIgnored var landedCloseSizes = LandedCloseSizes()
    @ObservationIgnored var closeSizingDepth = 0
    @ObservationIgnored var splitSizingDepth = 0
    /// Until this uptime, a ratio-only change is an explicit equalize the screens spring (Lawrence 2026-10-16).
    @ObservationIgnored public internal(set) var explicitReflowUntil: TimeInterval = 0
    static let explicitReflowWindow: TimeInterval = 0.6
    /// An explicit equalize is in its window now.
    public var animatesReflow: Bool { ProcessInfo.processInfo.systemUptime < explicitReflowUntil }
    @ObservationIgnored var widthOverrides: [ColumnID: GestureOverride] = [:]
    @ObservationIgnored var replies = TransactionReplies()
    /// Whether the app can send an ended value's command now (`EndedValues`); nil sends every one.
    @ObservationIgnored public var sendsNow: (@MainActor (LayoutIntent) -> Bool)?

    /// The last daemon snapshot, without local overrides. Restored when a
    /// transaction is rejected.
    @ObservationIgnored private(set) var daemonScreens: [LayoutScreen] = []

    public init(screens: [LayoutScreen] = [], activeScreenID: ScreenID? = nil, focusedPane: PaneID? = nil) {
        self.screens = screens
        daemonScreens = screens
        self.activeScreenID = activeScreenID ?? screens.first?.id
        self.focusedPane = focusedPane ?? screens.first?.layout.panes.first
    }

    // MARK: Daemon input

    /// Replaces the tree with a daemon snapshot. Keeps client-local focus and
    /// active screen when they still exist. A closed focused pane falls back to
    /// its nearest surviving neighbor before it (else after it, else the first).
    ///
    /// - Parameter lagging: The screens whose sizes are not the daemon's yet: a close's pane is out of the tree and
    ///   the layout of the same close has not arrived (`LayoutMapping.Result.lagging`). A shown close keeps its sizes
    ///   over such a tree (``LayoutSizingBatch/prepareSync(previous:newScreens:landed:lagging:in:)``).
    public func apply(screens newScreens: [LayoutScreen], lagging: Set<ScreenID> = []) {
        let previous = daemonScreens
        // Shown closes leaving the daemon's tree now reconcile column widths across pending closes.
        let (landed, sizedByDaemon) = LayoutSizingBatch.landedCloses(paneCloses, in: newScreens)
        LayoutSizingBatch.prepareSync(previous: previous, newScreens: newScreens, landed: landed, lagging: lagging, in: self)
        defer { LayoutSizingBatch.finishSync(previous: previous, newScreens: newScreens, landed: landed, sizedByDaemon: sizedByDaemon, in: self) }
        daemonScreens = newScreens
        resolvePaneCloses(in: newScreens); closeFocus.prune(paneCloses)
        splitOverrides = splitOverrides.filter { !$0.value.settled }
        widthOverrides = widthOverrides.filter { !$0.value.settled }
        // Equal screens (the echo of this client's own gesture, a snapshot
        // that changed another workspace) write nothing, so no observer runs.
        let next = overlaid(newScreens)
        if next != screens { screens = next }
        reconcileCanvases()
        if activeScreenID == nil || !screens.contains(where: { $0.id == activeScreenID }) {
            activeScreenID = screens.first?.id
        }
        if let focusedPane, screens.contains(where: { $0.contains(focusedPane) }) {
            return
        }
        // The focused pane closed. The app's focus coordinator picks the successor right after
        // (close-focus.md); until then the nearest surviving pane before it (after it at the
        // start) stands in, not the screen's first: the close's first frame already moves the
        // camera toward it (Lawrence 2026-10-20, closing the last column).
        let fallback = focusedPane.flatMap { Self.neighbor(of: $0, in: previous, on: activeScreen) } ?? activeScreen?.layout.panes.first
        if focusedPane != fallback {
            dismissFocusRing() // nobody keyed the stand-in
            focusedPane = fallback; closeFocus.noteApplyFallback(fallback)
        } else { closeFocus.resetPending() }
    }

    /// The pane of `screen` nearest before `closed` in its old order (`old`), else the nearest
    /// after it; nil when the old screen did not hold it.
    private static func neighbor(of closed: PaneID, in old: [LayoutScreen], on screen: LayoutScreen?) -> PaneID? {
        guard let screen, let order = old.first(where: { $0.id == screen.id })?.layout.panes,
              let index = order.firstIndex(of: closed) else { return nil }
        let live = Set(screen.layout.panes)
        return order[..<index].last(where: live.contains) ?? order[(index + 1)...].first(where: live.contains)
    }

    /// The daemon accepted the command carrying `transaction`. An ended
    /// gesture's override is dropped at the next snapshot; a live gesture
    /// keeps tracking the pointer.
    public func settleTransaction(_ transaction: LayoutTransactionID) {
        guard replies.answered(transaction) else { return } // a value of it is still on its way
        for (key, value) in splitOverrides where value.transaction == transaction && value.ended {
            splitOverrides[key]?.settled = true
        }
        for (key, value) in widthOverrides where value.transaction == transaction && value.ended {
            widthOverrides[key]?.settled = true
        }
    }

    /// The daemon rejected the command carrying `transaction`: drop its
    /// overrides and show the last daemon value at once.
    public func rejectTransaction(_ transaction: LayoutTransactionID) {
        replies.forget(transaction)
        let splits = splitOverrides.count, widths = widthOverrides.count
        splitOverrides = splitOverrides.filter { $0.value.transaction != transaction }
        widthOverrides = widthOverrides.filter { $0.value.transaction != transaction }
        guard splits != splitOverrides.count || widths != widthOverrides.count else { return }
        showOverlaid()
    }

    /// Shows the last daemon snapshot with every local override and pending close on it.
    func showOverlaid() {
        let shown = overlaid(daemonScreens)
        if shown != screens { screens = shown }
        closeFocus.noteOverlaid(focused: focusedPane, paneCloses: paneCloses, screens: screens)
        reconcileCanvases() // a canvas draws its own frames: a pane a close hid leaves it now
    }

    /// Applies live and unconfirmed overrides onto daemon screens. An ended
    /// override whose value the daemon already reports is confirmed and dropped.
    /// A pending pane close (`showPaneClose`) takes its pane out first.
    private func overlaid(_ source: [LayoutScreen]) -> [LayoutScreen] {
        var result = source
        for index in result.indices {
            var layout = result[index].layout
            layout = overlayingPaneCloses(layout)
            for (split, override) in splitOverrides {
                guard let incoming = layout.ratio(of: split) else { continue }
                if abs(incoming - override.value) < 0.002 {
                    if override.ended { splitOverrides[split] = nil }
                } else {
                    layout = layout.settingRatio(override.value, for: split)
                }
            }
            for (column, override) in widthOverrides {
                guard let incoming = layout.columns.first(where: { $0.id == column })?.width else { continue }
                if abs(incoming - override.value) < 0.002 {
                    if override.ended { widthOverrides[column] = nil }
                } else {
                    layout = layout.settingWidth(override.value, for: column)
                }
            }
            result[index].layout = layout
        }
        return result
    }

    // MARK: Queries

    public var activeScreen: LayoutScreen? { screens.first { $0.id == activeScreenID } }

    public func screen(containing pane: PaneID) -> LayoutScreen? { screens.first { $0.contains(pane) } }

    /// Shows `screens` as `body` changes them, ahead of the daemon's next snapshot (a floating pane's released frame).
    func showLocally(_ body: (inout [LayoutScreen]) -> Void) {
        var shown = screens
        body(&shown)
        if shown != screens { screens = shown }
    }

    // MARK: Focus and screens

    /// Focuses `pane` (client-local) and reports `.focus`.
    public func focus(_ pane: PaneID) { focus(pane, notify: true) }

    /// Focuses `pane` from `source` (a click, a scroll) and emits the intent.
    public func focus(_ pane: PaneID, source: ColumnFocusSource) { focus(pane, notify: true, source: source) }

    /// Focuses `pane`. `notify: false` mirrors a focus decided elsewhere
    /// (the app's focus coordinator) without emitting an intent.
    public func focus(_ pane: PaneID, notify: Bool, source: ColumnFocusSource = .programmatic) {
        guard let screen = screen(containing: pane) else { return }
        if activeScreenID != screen.id { activeScreenID = screen.id }
        if closeFocus.consumeStandIn(notify: notify, focused: focusedPane, target: pane) {
            lastFocusSource = source; if focusRingEarned != (source == .keyboard) { focusRingEarned = source == .keyboard }; focusedPane = pane; return
        }
        if !closeFocus.consumeProvisional(pane), focusedPane == pane {
            // A pointer or scroll can re-focus the already active pane. Keep the source current
            // so a keyboard ring is dismissed immediately, without letting passive programmatic
            // reveals overwrite that pointer state.
            if source == .pointer || source == .scroll { lastFocusSource = source; dismissFocusRing() }
            return
        }
        lastFocusSource = source
        if focusRingEarned != (source == .keyboard) { focusRingEarned = source == .keyboard }
        if focusedPane != pane { focusedPane = pane }
        enterAttention(pane)
        // A keyboard or programmatic focus on a canvas pans to it; a click or a scroll never does.
        if source != .pointer, source != .scroll { revealOnCanvas(pane, screen: screen.id) }
        // A floating pane that gets the focus comes to the front.
        if let raise = LayoutFloatingPane.raise(pane, in: screen.floating, source: source) { emit(raise) }
        if notify { emit(.focus(pane)) }
    }

    /// Escape, or a click on the focused pane: its ring goes, and focus stays where it is.
    public func dismissFocusRing() { if focusRingEarned { focusRingEarned = false } }

    /// Moves focus to the neighboring pane in `direction` on the active screen.
    /// `frames` are content-space pane frames; the view supplies them via
    /// `LayoutRootView.moveFocus(_:)`. Returns the newly focused pane.
    @discardableResult
    public func moveFocus(_ direction: LayoutDirection, frames: [PaneID: CGRect]) -> PaneID? {
        guard let focusedPane, let next = FocusNavigation.neighbor(of: focusedPane, direction: direction, frames: frames) else { return nil }
        focus(next, notify: true, source: .keyboard)
        return next
    }

    public func selectScreen(_ id: ScreenID) {
        guard activeScreenID != id, let screen = screens.first(where: { $0.id == id }) else { return }
        activeScreenID = id
        if focusedPane.map({ !screen.contains($0) }) ?? true {
            dismissFocusRing(); closeFocus.resetPending()
            focusedPane = screen.layout.panes.first
        }
        emit(.selectScreen(id))
    }

    /// Scrolls the column holding `pane` (default: the focused pane) to the
    /// center of the viewport and focuses that pane. Client-local: scroll offsets are never sent to the
    /// daemon. Returns false when the pane is not in a columns screen.
    @discardableResult
    public func centerColumn(containing pane: PaneID? = nil) -> Bool {
        guard let pane = pane ?? focusedPane, screen(containing: pane)?.layout.column(containing: pane) != nil else { return false }
        focus(pane)
        centerRequest = ColumnCenterRequest(pane: pane, sequence: (centerRequest?.sequence ?? 0) &+ 1)
        return true
    }

    /// Scrolls the column holding `pane` into view, the least that shows it, and leaves focus where it
    /// is: a tab opened beside a chat that keeps focus (cx-27j7). The strip otherwise follows focus
    /// only, so a column added out of view would stay there. Client-local, like ``centerColumn(containing:)``.
    public func revealColumn(containing pane: PaneID) {
        revealRequest = ColumnCenterRequest(pane: pane, sequence: (revealRequest?.sequence ?? 0) &+ 1)
    }

    // MARK: Divider and column gestures

    /// Sets a divider ratio locally. Only the `.ended` value is reported (one
    /// daemon command per drag): a live value moves the layout here and
    /// nowhere else, so a drag costs the daemon nothing until it ends.
    public func setSplitRatio(_ split: SplitID, ratio: Double, transaction: LayoutTransactionID, phase: LayoutGesturePhase) {
        let ratio = min(max(ratio, SplitRatio.range.lowerBound), SplitRatio.range.upperBound)
        updateScreen(where: { $0.ratio(of: split) != nil }) { $0.settingRatio(ratio, for: split) }
        splitOverrides[split] = GestureOverride(value: ratio, transaction: transaction, ended: phase == .ended)
        if phase == .ended { expectReply(transaction); emit(.setSplitRatio(split, ratio: ratio, transaction: transaction, phase: phase)) }
    }

    /// Drops sent (ended) ratio overrides and pending split-sizing overrides of `splits`: a newer change owns
    /// their ratios now. A live pointer drag's override stays.
    func supersedeSentRatios(_ splits: Set<SplitID>) {
        guard !splits.isEmpty else { return }
        splitOverrides = splitOverrides.filter { !splits.contains($0.key) || (!$0.value.ended && $0.value.kind != .pendingSplitSizing) }
    }

    /// Drops the sent (ended) width overrides of `columns`: a newer change owns their widths now. A
    /// live gesture's override stays.
    func supersedeSentWidths(_ columns: Set<ColumnID>) {
        guard !columns.isEmpty else { return }
        widthOverrides = widthOverrides.filter { !columns.contains($0.key) || !$0.value.ended }
    }

    /// Sets a column width locally; reports only the `.ended` value, like `setSplitRatio`.
    public func setColumnWidth(_ column: ColumnID, width: Double, transaction: LayoutTransactionID, phase: LayoutGesturePhase) {
        let width = min(max(width, ColumnWidthPreset.widthRange.lowerBound), ColumnWidthPreset.widthRange.upperBound)
        guard let anyPane = screens.lazy.compactMap({ $0.layout.columns.first { $0.id == column }?.root.panes.first }).first else { return }
        updateScreen(where: { layout in layout.columns.contains { $0.id == column } }) { $0.settingWidth(width, for: column) }
        widthOverrides[column] = GestureOverride(value: width, transaction: transaction, ended: phase == .ended)
        if phase == .ended { expectReply(transaction); emit(.setColumnWidth(column, anyPane: anyPane, width: width, transaction: transaction, phase: phase)) }
    }

    /// Marks the start and end of a pointer gesture so views skip animation
    /// while the pointer drives the layout.
    public func setGestureActive(_ active: Bool) {
        if isGestureActive != active { isGestureActive = active }
    }

    /// Cancels a pointer gesture that will get no release (its divider or
    /// column went away mid-drag): its overrides drop, the last daemon
    /// values show, and `.cancelGesture` tells the App. Nothing of the
    /// gesture reached the daemon (live values are local).
    public func cancelGesture(_ transaction: LayoutTransactionID) {
        rejectTransaction(transaction)
        emit(.cancelGesture(transaction))
    }

    /// Rewrites the one screen whose layout matches `owns` (a split or a
    /// column belongs to one screen): a drag frame touches only the screen
    /// it drags, and writes nothing when the value is already in place.
    func updateScreen(where owns: (ScreenLayout) -> Bool, _ transform: (ScreenLayout) -> ScreenLayout) {
        guard let index = screens.firstIndex(where: { owns($0.layout) }) else { return }
        let layout = transform(screens[index].layout)
        if layout != screens[index].layout { screens[index].layout = layout }
    }

    // MARK: Structure

    public func dropTab(_ tab: TabID, on target: DropTarget) {
        emit(.dropTab(tab, target))
    }

    public func reportScroll(screen: ScreenID, leadingColumn: ColumnID) {
        emit(.scrollTo(screen, column: leadingColumn))
    }

    // MARK: View reports

    /// Called by the view when pane visibility changes. `keepAlive`
    /// includes the visible panes.
    /// The root's layout pass reports here (``LayoutRootView/updateVisibility()``): the compares read the stored sets
    /// unobserved (``LayoutPassReads``), or the next report would mark the root for one more layout.
    public func reportVisiblePanes(_ panes: Set<PaneID>, keepAlive: Set<PaneID>) {
        if _visiblePanes != panes { visiblePanes = panes }
        let keepAlive = keepAlive.union(panes)
        if _keepAlivePanes != keepAlive { keepAlivePanes = keepAlive }
    }

    /// What the root's layout pass reads, unobserved. AppKit (macOS 26 and later) tracks each observable read in a view's
    /// `layout()` and marks the view for layout when that value changes. The root lays out from its snapshot syncs
    /// (`LayoutRootView.sync`), so its pass must not subscribe it: a key press's `screens` change re-ran the root's
    /// layout in the spring's first frame with no size change (RESIZE P0 5, `KeyResizeLayoutsPerFrameTests`). Same
    /// values as the observed properties; read them nowhere a change must be heard.
    @MainActor struct LayoutPassReads {
        let model: LayoutModel
        var activeScreenID: ScreenID? { model._activeScreenID }
        var focusedPane: PaneID? { model._focusedPane }
        var activeScreen: LayoutScreen? { model._screens.first { $0.id == model._activeScreenID } }
    }

    /// The reads for the root's layout pass (``LayoutPassReads``).
    var layoutPassReads: LayoutPassReads { LayoutPassReads(model: self) }

    func emit(_ intent: LayoutIntent) {
        intentHandler?(intent)
    }

    /// An ended value of `transaction` goes out: a command the app settles at its reply (``settleTransaction(_:)``).
    func expectReply(_ transaction: LayoutTransactionID) { if intentHandler != nil { replies.expect(transaction) } }
}
