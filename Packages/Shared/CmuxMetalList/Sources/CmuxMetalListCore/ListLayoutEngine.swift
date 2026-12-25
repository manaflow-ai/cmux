import CoreGraphics
import Foundation

/// A row as one frame draws it: its display list, where it is in the viewport, and the motion applied to it.
public struct ListVisibleRow {
    public var id: String
    /// The row's index among the shown rows; nil for a row animating out (a ghost).
    public var index: Int?
    public var row: ListRow?
    public var display: ListRowDisplay
    /// Top-left in viewport points, motion included.
    public var origin: CGPoint
    public var opacity: CGFloat
    /// Scale about the row's centre.
    public var scale: CGFloat
    /// Per-primitive motion by tag (a chevron mid-turn, a badge fading in).
    public var overrides: [ListTag: ListPrimitiveOverride]
    /// Tagged primitives the row's last layout no longer has, fading out (`display` is their old display).
    public var fadingOut: [ListFadingPrimitive]
    /// Tags the host hides (the title under a rename field).
    public var hidden: Set<ListTag>
    public var isLifted: Bool
    /// Drawn under the row in row coordinates (the lifted row's shadow).
    public var under: [ListDrawItem]
    public var clip: CGRect? = nil // Clips all the row draws, viewport points (a fold or an insert); nil: none.

    public var frame: CGRect {
        CGRect(x: origin.x, y: origin.y, width: display.key.width, height: display.height)
    }
}

/// Motion on one tagged primitive, added to what the layout says.
public struct ListPrimitiveOverride: Sendable {
    public var dx: CGFloat = 0
    public var dy: CGFloat = 0
    public var rotation: CGFloat = 0
    /// Multiplies the primitive's opacity.
    public var opacity: CGFloat = 1
    /// Scales the primitive about its centre (symbols; `ListMotion.appearScales`).
    public var scale: CGFloat = 1

    public init(dx: CGFloat = 0, dy: CGFloat = 0, rotation: CGFloat = 0, opacity: CGFloat = 1, scale: CGFloat = 1) {
        (self.dx, self.dy, self.rotation, self.opacity, self.scale) = (dx, dy, rotation, opacity, scale)
    }
}

/// A primitive of an earlier layout fading out.
public struct ListFadingPrimitive {
    public var display: ListRowDisplay
    public var item: Int
    public var opacity: CGFloat
    /// Scales it about its centre as it goes (`ListMotion.appearScales`).
    public var scale: CGFloat = 1
}

/// A highlight placed in the viewport.
public struct ListPlacedHighlight {
    public var kind: ListHighlightKind
    public var rowID: String
    public var highlight: ListHighlight
    public var opacity: CGFloat
}

/// One frame's worth of drawing.
public struct ListFrame {
    public var rows: [ListVisibleRow] = []
    /// Drawn under the rows.
    public var highlights: [ListPlacedHighlight] = []
    /// The host's mark (`ListLayoutEngine.contentMark`): drawn over the rows in place and under a lifted or landing row.
    public var marks: [ListPlacedHighlight] = []
    /// The scroll offset drawn (rubber band included).
    public var offset: Double = 0
    public var contentHeight: Double = 0
    public var viewportSize: CGSize = .zero
    public var time: Double = 0
    /// Shown rows the frame had no display for: 0 by construction, counted to prove it.
    public var blankRows = 0
    /// Rows the frame looked at (its cost; independent of the list's length).
    public var visitedRows = 0
    /// Rows laid out on the main thread for this frame because the background had not reached them.
    public var syncLayouts = 0
    /// Whether a spinner is on screen (the frame loop keeps running).
    public var hasSpinner = false
    /// Reduce Motion: dots hold still and breathe, shimmers do not draw.
    public var reducedMotion = false

    public init() {}
}

/// Counters a bench reads.
public struct ListEngineCounters: Sendable {
    public var rowsLaidOut = 0
    public var syncLayouts = 0
    public var backgroundLayouts = 0
    /// Background landings below every drawn row, which drew no frame (`onGeometryChanged`).
    public var landingsOffScreen = 0
    public var blankFrames = 0
    public var frames = 0
    public var snapshotsApplied = 0
    /// Of those, the ones applied as edits (`apply(_ edit:animated:options:)`): only the rows that came, went or changed.
    public var editsApplied = 0
    /// Rows an apply wrote into the list: every row for a whole snapshot, the rows edited for an edit.
    public var rowsApplied = 0
    /// Row ids an apply wrote to or took out of the index of rows by id (every row for a whole snapshot).
    public var rowsIndexed = 0
    /// Rows a keyed `update(rows:)` changed in place (the rest of the list untouched).
    public var rowsUpdated = 0
    /// Heights the presenter estimated (rows not laid out, whose content the list had not measured before).
    public var heightsEstimated = 0
    /// Times every row was laid out again, by cause: a new viewport width, a new screen scale, a new appearance.
    public var widthRelayouts = 0
    public var scaleRelayouts = 0
    public var appearanceRelayouts = 0
    /// Of those, the ones after the first frame: every row on screen laid out again, on the main thread.
    public var relayoutsAfterFirstFrame = 0

    public init() {}
}

/// The list without any view: the snapshot, the row layout cache, virtualization over a Fenwick index of heights,
/// motion (FLIP for rows that move, fades for rows that come and go, per-primitive motion for tagged parts),
/// highlights, scroll anchoring and drag geometry. Main thread only; rows lay out on a background queue when the
/// presenter allows it. Hosts (`MetalListView`) feed it events and draw its `ListFrame`s.
public final class ListLayoutEngine {
    public let presenter: ListRowPresenter
    public let fonts: ListFontRegistry
    public var motion: ListMotion
    public weak var dragDelegate: ListDragDelegate?

    public internal(set) var snapshot = ListSnapshot()
    public internal(set) var items: [ListItem] = []
    internal(set) var indexByID = ListIDIndex()
    /// Each section's first row's index in `items` (after its header): where a keyed update finds a row in `snapshot`.
    var sectionRowStarts: [Int] = []
    internal(set) var geometry = Geometry()
    private(set) var cache: [String: ListRowDisplay] = [:]

    public private(set) var width: CGFloat = 0
    public private(set) var scale: CGFloat = 2
    public private(set) var appearance = ListAppearance()
    public private(set) var viewportHeight: Double = 0
    public var scroller = ListScroller()
    /// Points laid out (not drawn) beyond each edge, as a fraction of the viewport.
    public var overscan: Double = 0.5
    /// A drag leaves every row in its slot, the lifted row's own slot empty, and proposes the slot under the finger
    /// on that still layout; the host shows where the row lands (a line). A UICollectionView's drag with an
    /// unspecified intent, as the phone's UIKit Workspaces list does. Off: the rows part around a gap that follows the
    /// row (the Mac sidebar).
    public var dragKeepsSlots = false
    /// Set: a drag autoscrolls with these bands, measured inside the content insets (a UICollectionView scrolls
    /// when the finger nears the visible area's edge, the composer's top on the phone). Nil: 44 pt bands at the
    /// viewport's edges (the Mac sidebar).
    public var autoscrollBand: ListAutoscrollBand?
    /// With `dragKeepsSlots`, the lifted row's own slot shows the row at this opacity, as a UICollectionView keeps its
    /// drag source's cell, dimmed (the phone's UIKit Workspaces list: 0.5); nil, the slot stays empty.
    public var dragSourceOpacity: Double?
    /// The system draws the lifted row (iOS: the drag's targeted preview, moved by the render server, as a
    /// UICollectionView's): the engine draws no lifted row, no flight into its slot on a drop or back on a cancel, and
    /// no landing into a folded group (`droppedLanding` says where the system's preview lands). Drawn by the engine on
    /// the main thread, the lifted row stood still for 100 to 240 ms whenever the main thread was held mid-drag (the
    /// parity clips at d6ef20ba and 6816e940), where the UIKit list's preview went on.
    public var dragPreviewIsSystems = false
    /// The parts of a row that animate on their own when its content changes, as SwiftUI's `.animation(_:value:)` on a
    /// cell's views: given a row's content before and after, the tags that move and each one's curve. Asked for a
    /// change applied without animation (a publication from elsewhere, with no transaction); a change applied animated
    /// animates every tagged part on `motion`'s curves as before. Under Reduce Motion nothing is asked.
    public var partMotion: ((_ old: ListRow, _ new: ListRow) -> [ListTag: ListCurve])?
    /// Rows whose parts `partMotion` set moving in the apply under way: an unanimated apply keeps their motion.
    private var partsStarted: Set<String> = []
    /// The last drop into a folded group (`landDroppedRow`): the dropped row and the row it lands in, inset by
    /// `insetX` at each side and `insetY` at top and bottom.
    public private(set) var droppedLanding: (rowID: String, into: String, insetX: Double, insetY: Double)?
    /// Rows the system's context menu preview stands in for (iOS): each keeps its slot, its place in the motion
    /// bookkeeping and its frame row, drawn at opacity 0, as a UICollectionView hides a cell while its menu preview
    /// lifts it. A row drawn there as well showed through the menu's translucent platter as the menu rose
    /// (WorkspacesMetalParityUITests' rename clip, every run to f12c7d8f: a second copy of the row under the menu).
    /// Its highlights and the host's views over it follow the row's opacity. A lifted (dragged) row is drawn. Its
    /// ghosts (a copy fading out where an apply took it from) are clear too: the phone's dropped row, hidden under the
    /// system's drop preview, showed a faint copy in its slot above the landing card (the within-group clip at
    /// f6e38116, 6 frames), where the collection view's slot is empty until the preview lands.
    public var previewedRows: Set<String> = [] {
        didSet { if previewedRows != oldValue { setNeedsDisplay() } }
    }
    /// A mark the host places in the list's content (the drop line between still rows): drawn over the rows in place,
    /// as the phone's UIKit list puts its line over the cells (zPosition 1000), and under a lifted or landing row, so a
    /// lifted row passes over it. Content coordinates: a slot frame's y plus `offset`.
    public var contentMark: ListHighlight? {
        didSet { if contentMark != oldValue { setNeedsDisplay() } }
    }
    /// How far ahead (screens) the background lays rows out.
    public var prefetchScreens: Double = 2
    /// Lays rows out on a background queue before they are needed (when the presenter allows it).
    public var backgroundLayout: Bool
    /// Rows kept laid out at most; the farthest from the viewport go first.
    public var cacheLimit = 2_000
    /// Space above the first row and below the last.
    public var contentInsetTop: Double = 0 { didSet { geometry.insetTop = contentInsetTop; contentSizeChanged() } }
    public var contentInsetBottom: Double = 0 { didSet { contentSizeChanged() } }

    public internal(set) var selection: Set<String> = []
    public internal(set) var hoveredID: String?
    public private(set) var pressedID: String?
    public private(set) var renamingID: String?
    /// The window is not key: rows draw their inactive state.
    public var isInactive = false { didSet { if isInactive != oldValue { stateChanged(nil) } } }
    private var hidden: [String: Set<ListTag>] = [:]

    public private(set) var now: Double = 0
    public internal(set) var counters = ListEngineCounters()
    public private(set) var needsDisplay = true
    /// The background laid a row out, or something else changed while no frame was asked for: the host wakes its
    /// display link.
    public var onNeedsDisplay: (() -> Void)?
    /// Rows laid out in the background landed below every drawn row, so nothing on screen moved and no frame is
    /// drawn for them: the host follows the new content height (its scroll view) and drops what it cached of the
    /// rows' frames. Nil: such a landing draws a frame, as any other does.
    public var onGeometryChanged: (() -> Void)?

    // Motion state.
    private(set) var rowMotion: [String: RowMotion] = [:]
    var ghosts: [Ghost] = []
    /// Additive motion (`ListMotion.additive`): each row's offset, opacity and open height as Core Animation terms, and
    /// the fold bands clipping the rows a fold hides or shows (`ListLayoutEngine+Additive`).
    var rowTracks: [String: RowTrack] = [:]
    var bands: [String: ListFoldBand] = [:]
    private var selectionShift = (x: ListAnimatedValue(0), y: ListAnimatedValue(0), w: ListAnimatedValue(0),
                                  h: ListAnimatedValue(0))
    private var hoverFade: [String: ListAnimatedValue] = [:]
    /// Ids drawn by the last frame, with their viewport y (FLIP's "first").
    private(set) var lastDrawn: [String: Double] = [:]
    public private(set) var lastFrame = ListFrame()

    // Drag.
    private(set) var drag: DragState?
    private(set) var settle: (id: String, viewportY: Double, scale: Double)?
    /// The settling row's x as it was dropped (it can be held off to the side).
    private var settleX: Double = 0
    /// Set inside `listPerformDrop`: a dropped row that leaves the list lands inside this row's box.
    private var settleInto: (id: String, insetX: Double, insetY: Double)?
    /// The dropped row's display as it was drawn lifted (its rounded card), for a landing (`landDroppedRow`).
    private var settleDisplay: ListRowDisplay?

    private let queue = DispatchQueue(label: "cmux.metal-list.layout", qos: .userInitiated)
    private var inFlight: Set<String> = []

    public init(presenter: ListRowPresenter, motion: ListMotion = .default, fonts: ListFontRegistry = ListFontRegistry()) {
        self.presenter = presenter
        self.motion = motion
        self.fonts = fonts
        backgroundLayout = presenter.layoutIsThreadSafe
    }

    // MARK: Geometry

    struct Geometry {
        var heights = ListHeightIndex()
        var insetTop: Double = 0
        var drag: (index: Int, height: Double, gap: Int?)?

        /// A row's slot top in content coordinates (the drag's removal and gap included).
        func top(_ index: Int) -> Double {
            var y = heights.top(index)
            if let drag {
                if index > drag.index { y -= drag.height }
                let remaining = index < drag.index ? index : index - 1
                if let gap = drag.gap, remaining >= gap { y += drag.height }
            }
            return y + insetTop
        }
    }

    public var contentHeight: Double { geometry.heights.total + contentInsetTop + contentInsetBottom }

    private func contentSizeChanged() {
        scroller.contentHeight = contentHeight
        setNeedsDisplay()
    }

    public func setNeedsDisplay() {
        if !needsDisplay {
            needsDisplay = true
            onNeedsDisplay?()
        }
    }

    /// The viewport's size and the screen's scale. A new width or scale lays rows out again (lazily: the visible
    /// ones first).
    public func setViewport(width: CGFloat, height: Double, scale: CGFloat) {
        let relayout = width != self.width || scale != self.scale
        if width != self.width { counters.widthRelayouts += 1 }
        if scale != self.scale { counters.scaleRelayouts += 1 }
        self.width = width
        self.scale = scale
        viewportHeight = height
        scroller.viewportHeight = height
        if relayout { reestimateHeights() }
        setNeedsDisplay()
    }

    /// A new appearance (dark mode, Dynamic Type, contrast) lays every row out again.
    public func setAppearance(_ appearance: ListAppearance) {
        guard appearance != self.appearance else { return }
        self.appearance = appearance
        counters.appearanceRelayouts += 1
        reestimateHeights()
        setNeedsDisplay()
    }

    /// Every row is laid out again (the presenter's look changed).
    public func invalidateAllRows() {
        cache.removeAll(keepingCapacity: true)
        reestimateHeights()
        setNeedsDisplay()
    }

    /// Lays these rows out again (their look changed without their content hash changing).
    public func invalidateRows(_ ids: [String]) {
        for id in ids { cache[id] = nil }
        setNeedsDisplay()
    }

    private func reestimateHeights() {
        // No width yet: the heights wait for it (`apply`), so the scale and appearance a new view gets as it joins its
        // window, and then its first width, estimate every row once instead of three times (5000 rows: 9054
        // estimates at open, 2026-12-22).
        guard width > 0 else { return }
        if counters.frames > 0 { counters.relayoutsAfterFirstFrame += 1 }
        let anchor = anchorRow()
        var heights: [Double] = []
        heights.reserveCapacity(items.count)
        for item in items {
            let key = layoutKey(item.row)
            if let display = cache[item.row.id], display.key == key {
                heights.append(Double(display.height))
            } else {
                counters.heightsEstimated += 1
                heights.append(Double(presenter.estimatedHeight(for: item.row, context: context(for: item.row))))
            }
        }
        geometry.heights.rebuild(heights)
        contentSizeChanged()
        restoreAnchor(anchor)
    }

    // MARK: Layout

    public func context(for row: ListRow) -> ListLayoutContext {
        ListLayoutContext(width: width, scale: scale, appearance: appearance, state: state(of: row.id), fonts: fonts)
    }

    public func state(of id: String) -> ListRowState {
        var state: ListRowState = []
        if selection.contains(id) { state.insert(.selected) }
        if hoveredID == id { state.insert(.hovered) }
        if pressedID == id { state.insert(.pressed) }
        if renamingID == id { state.insert(.renaming) }
        if drag?.id == id { state.insert(.lifted) }
        if let target = drag?.target, target.intoRowID == id { state.insert(.dropTarget) }
        if isInactive { state.insert(.inactive) }
        return state
    }

    func layoutKey(_ row: ListRow) -> ListLayoutKey {
        ListLayoutKey(contentHash: row.contentHash, width: width, scale: scale, appearance: appearance,
                      state: state(of: row.id))
    }

    /// Lays out one row now (the presenter, on this thread).
    public static func layout(_ row: ListRow, presenter: ListRowPresenter, context: ListLayoutContext)
        -> ListRowDisplay {
        var builder = ListDisplayBuilder(context: context)
        let height = presenter.layout(row, into: &builder)
        let key = ListLayoutKey(contentHash: row.contentHash, width: context.width, scale: context.scale,
                                appearance: context.appearance, state: context.state)
        return builder.finish(key: key, height: max(0, height))
    }

    /// The row's display for the current key, laying it out on this thread when the cache has none.
    @discardableResult
    func display(at index: Int, sync: inout Int) -> ListRowDisplay {
        let row = items[index].row
        let key = layoutKey(row)
        if let cached = cache[row.id], cached.key == key { return cached }
        let display = Self.layout(row, presenter: presenter, context: context(for: row))
        counters.rowsLaidOut += 1
        sync += 1
        install(display, id: row.id, index: index, animated: false)
        return display
    }

    /// The display of a row by id, if laid out for the current key.
    public func cachedDisplay(_ id: String) -> ListRowDisplay? {
        guard let index = indexByID[id] else { return nil }
        let display = cache[id]
        return display?.key == layoutKey(items[index].row) ? display : nil
    }

    /// Puts a new display in the cache. A height change moves the rows below (callers keep the anchor row still).
    private func install(_ display: ListRowDisplay, id: String, index: Int, animated: Bool) {
        let old = cache[id]
        cache[id] = display
        if let old, animated { animatePrimitives(id: id, from: old, to: display) }
        let height = Double(display.height)
        guard height != geometry.heights.height(index) else { return }
        geometry.heights.set(index, height)
        scroller.contentHeight = contentHeight
    }

    // MARK: Snapshots

    /// Shows `snapshot`. Rows keep their identity by id: with `animated`, rows that moved spring from where they
    /// were drawn to their new slots, new rows fade and slide in, removed rows fade out where they were, and
    /// tagged primitives of changed rows animate (a collapsing group's chevron, a new badge).
    public func apply(_ snapshot: ListSnapshot, animated: Bool) {
        apply(snapshot, animated: animated, options: ListApplyOptions())
    }

    /// `apply(_:animated:)` with what one change knows of its own motion (`ListApplyOptions`): its begin time, the fold
    /// it is, where rows the list held outside the old snapshot were, and the snapshot's insets (set here, after the old
    /// layout is read, so the old rows' places are the old insets').
    public func apply(_ snapshot: ListSnapshot, animated: Bool, options: ListApplyOptions) {
        let start = startApply(options)
        let oldIndex = indexByID

        self.snapshot = snapshot
        let oldItems = items
        items = snapshot.flattened()
        let newIndex = ListIDIndex(items)
        indexByID = newIndex
        counters.rowsIndexed += items.count
        counters.rowsApplied += items.count
        sectionRowStarts = Self.rowStarts(of: snapshot)
        if let lifted = drag {
            if let index = newIndex[lifted.id] { drag?.index = index } else { drag = nil }
        }
        if selection.contains(where: { newIndex[$0] == nil }) { selection = selection.filter { newIndex[$0] != nil } }
        if let hovered = hoveredID, newIndex[hovered] == nil { hoveredID = nil }

        // Heights: a row laid out at this width keeps its height (rows on screen whose content changed are laid out
        // again below; others when they next show, keeping the anchor), the rest estimate.
        var heights: [Double] = []
        heights.reserveCapacity(items.count)
        // Rows found where they were (the next old row, or one a few further: rows before it went) with the same
        // content keep the height they had, with no look-up: a layout always set its row's height there, and a new
        // width or appearance set them all. A few rows came or went in 5000: 5000 look-ups saved.
        var cursor = 0
        let oldGeometry = start.geometry
        // No width yet: nothing to measure against; the first width estimates every row (`setViewport`).
        if width <= 0 { heights = [Double](repeating: 0, count: items.count) }
        for item in items where width > 0 {
            if cursor < oldItems.count {
                var at = cursor
                let limit = min(oldItems.count, cursor + 4)
                while at < limit, oldItems[at].row.id != item.row.id { at += 1 }
                if at < limit {
                    cursor = at + 1
                    if at < oldGeometry.heights.count, oldItems[at].row.contentHash == item.row.contentHash {
                        heights.append(oldGeometry.heights.height(at))
                        continue
                    }
                }
            }
            heights.append(height(for: item.row) {
                oldIndex[item.row.id].flatMap { old in
                    old < oldItems.count && old < oldGeometry.heights.count
                        ? (contentHash: oldItems[old].row.contentHash, height: oldGeometry.heights.height(old)) : nil
                }
            })
        }
        geometry.heights.rebuild(heights)
        if let state = drag {
            let gap = state.gap.map { min($0, max(0, items.count - 1)) }
            drag?.gap = gap
            geometry.drag = dragKeepsSlots ? nil : (state.index, state.height, gap)
        } else {
            geometry.drag = nil
        }
        finishApply(start, animated: animated, options: options,
                    oldIndex: { oldIndex[$0] },
                    oldRow: { id in oldIndex[id].flatMap { $0 < oldItems.count ? oldItems[$0].row : nil } },
                    whole: (oldIndex, oldItems))
    }

    /// A row's height in an apply when it is not where it was with the same content: its layout at this width, else
    /// (`old`: its content hash and height before) the height it had with the same content (an estimate, or a layout
    /// dropped from the cache), else an estimate.
    func height(for row: ListRow, old: () -> (contentHash: Int, height: Double)?) -> Double {
        if let display = cache[row.id], display.key.width == width, display.key.scale == scale,
           display.key.appearance == appearance {
            return Double(display.height)
        }
        if let old = old(), old.contentHash == row.contentHash { return old.height }
        counters.heightsEstimated += 1
        return Double(presenter.estimatedHeight(for: row, context: context(for: row)))
    }

    /// What an apply reads of the list before it changes it, its own motion aside (`startApply`).
    struct ApplyStart {
        var geometry: Geometry
        var offset: Double
        var anchor: (id: String, top: Double)?
        /// Each moving row's offset as drawn.
        var motion: [String: Double]
    }

    /// An apply's first steps, whole or by edits: the old layout read, then the snapshot's insets set, and a drop's
    /// gap closed.
    func startApply(_ options: ListApplyOptions) -> ApplyStart {
        counters.snapshotsApplied += 1
        let start = ApplyStart(geometry: geometry, offset: scroller.offset, anchor: anchorRow(),
                               motion: rowMotion.mapValues { $0.dy.value })
        if let insets = options.insets {
            if contentInsetTop != insets.top { contentInsetTop = insets.top }
            if contentInsetBottom != insets.bottom { contentInsetBottom = insets.bottom }
        }
        // A drop in progress (the host applies the moved rows from `listPerformDrop`): the new layout has no gap.
        if settle != nil {
            drag = nil
            geometry.drag = nil
        }
        return start
    }

    /// An apply's last steps, once `items`, `indexByID`, the heights and the snapshot are the new list's, whole or by
    /// edits: rows on screen laid out again, the anchor kept, and the motion. `oldIndex` and `oldRow`: a row's index and
    /// row before the change; `whole`: the old list itself (additive motion reads it; an apply by edits never runs it).
    func finishApply(_ start: ApplyStart, animated: Bool, options: ListApplyOptions, oldIndex: (String) -> Int?,
                     oldRow: (String) -> ListRow?, whole: (index: ListIDIndex, items: [ListItem])?) {
        let oldGeometry = start.geometry, oldOffset = start.offset, oldMotion = start.motion
        // Rows on screen whose content changed lay out now, so their new heights move their neighbours in this same
        // animation and their tagged primitives animate from the old layout.
        var sync = 0
        partsStarted = []
        defer { partsStarted = [] }
        for id in lastDrawn.keys {
            guard let index = indexByID[id] else { continue }
            let row = items[index].row
            if let cached = cache[id], cached.key != layoutKey(row) {
                let display = Self.layout(row, presenter: presenter, context: context(for: row))
                counters.rowsLaidOut += 1
                sync += 1
                cache[id] = display
                if animated {
                    animatePrimitives(id: id, from: cached, to: display)
                } else if let old = oldRow(id) {
                    animateParts(id: id, old: old, new: row, from: cached, to: display)
                }
                geometry.heights.set(index, Double(display.height))
            }
        }
        counters.syncLayouts += sync
        scroller.contentHeight = contentHeight

        // Keep the person's place: the first row they saw stays where it was (unless they were at the top).
        if let anchor = start.anchor, oldOffset > scroller.minOffset + 0.5, let index = indexByID[anchor.id] {
            scroller.shift(by: geometry.top(index) - anchor.top)
        }
        let newOffset = scroller.offset
        let settling = settle
        settle = nil
        // A dropped row the snapshot no longer has, which the host asked to land inside another row: its display,
        // taken before the cache lets it go.
        var landing: (into: (id: String, insetX: Double, insetY: Double), display: ListRowDisplay)?
        if let settling, let into = settleInto, indexByID[settling.id] == nil,
           let display = settleDisplay ?? cache[settling.id] {
            landing = (into, display)
        }
        settleInto = nil
        settleDisplay = nil

        if !animated || motion.reducedOrNone {
            // Rows take their places at once; the parts a cell animates on its own in this change (`partMotion`) go on.
            let parts = rowMotion.filter { partsStarted.contains($0.key) }.mapValues { started in
                var kept = RowMotion()
                kept.primitives = started.primitives
                kept.fading = started.fading
                return kept
            }
            rowMotion.removeAll()
            rowMotion = parts
            // A landing dropped row flies on: the data path's model of the move follows the drop's apply, unanimated
            // too, and cleared it in its first frame (the folded-group clip at 1d8ad998: no shrink, the row gone).
            ghosts.removeAll { !$0.lands }
            rowTracks.removeAll()
            bands.removeAll()
            if let settling, let landing, !motion.reducedOrNone, !dragPreviewIsSystems {
                land(settling, display: landing.display, into: landing.into, offset: newOffset)
            }
            dropRemovedFromCache()
            if let settling { stateChanged(settling.id) }
            // A drop on a still layout: the rows take their places at once and the dropped row flies from the finger
            // into its slot (a collection view's drop preview), unless motion is reduced.
            if let settling, dragKeepsSlots, !motion.reducedOrNone, !dragPreviewIsSystems,
               let index = indexByID[settling.id] {
                startSettle(id: settling.id, index: index, fromViewportY: settling.viewportY, scale: settling.scale)
            }
            if drag != nil { updateDropTarget() }
            setNeedsDisplay()
            return
        }

        if motion.additive, let whole {
            applyAdditive(AdditiveChange(oldGeometry: oldGeometry, oldIndex: whole.index, oldItems: whole.items, newIndex: indexByID,
                                         begin: options.begin ?? now, fold: options.fold, formerTops: options.formerTops, laterTops: options.laterTops,
                                         skipped: [drag?.id, settling?.id].compactMap { $0 }))
            dropRemovedFromCache()
            if let settling, let index = indexByID[settling.id] {
                if !dragPreviewIsSystems {
                    startSettle(id: settling.id, index: index, fromViewportY: settling.viewportY, scale: settling.scale)
                }
                stateChanged(settling.id)
            }
            if drag != nil { updateDropTarget() }
            setNeedsDisplay()
            return
        }

        // FLIP: every row drawn before, or due on screen now, starts where it was drawn.
        let range = visibleRange(offset: newOffset)
        var candidates = Set(lastDrawn.keys)
        for index in range { candidates.insert(items[index].row.id) }
        let limit = viewportHeight + 200
        for id in candidates {
            guard let index = indexByID[id], drag?.id != id, settling?.id != id else { continue }
            let newY = geometry.top(index) - newOffset
            if let old = oldIndex(id) {
                let oldY = oldGeometry.top(old) + (oldMotion[id] ?? 0) - oldOffset
                // A row from far away enters from just past the edge, not from thousands of points out.
                let delta = min(max(oldY - newY, -limit - newY), limit + viewportHeight - newY)
                if abs(delta) < 0.25 { continue }
                var state = rowMotion[id] ?? RowMotion()
                state.dy.animate(from: delta, curve: motion.move, now: now)
                rowMotion[id] = state
            } else if range.contains(index) {
                var state = rowMotion[id] ?? RowMotion()
                state.opacity.animate(from: 0, curve: motion.insert, now: now)
                if motion.insertOffset != 0 { state.dy.animate(from: Double(motion.insertOffset), curve: motion.insert, now: now) }
                if motion.insertScale != 1 { state.scale.animate(from: Double(motion.insertScale), curve: motion.insert, now: now) }
                rowMotion[id] = state
            }
        }
        // Rows that left fade out where they were drawn.
        for (id, drawnY) in lastDrawn where indexByID[id] == nil {
            guard let display = cache[id] else { continue }
            var ghost = Ghost(id: id, display: display, contentY: drawnY + newOffset)
            ghost.opacity.animate(to: 0, curve: motion.remove, now: now)
            if motion.removeOffset != 0 { ghost.dy.animate(to: Double(motion.removeOffset), curve: motion.remove, now: now) }
            ghosts.append(ghost)
            rowMotion[id] = nil
        }
        if let settling, let landing, !dragPreviewIsSystems {
            ghosts.removeAll { $0.id == settling.id }
            land(settling, display: landing.display, into: landing.into, offset: newOffset)
        }
        dropRemovedFromCache()
        if let settling, let index = indexByID[settling.id] {
            if !dragPreviewIsSystems {
                startSettle(id: settling.id, index: index, fromViewportY: settling.viewportY, scale: settling.scale)
            }
            stateChanged(settling.id)
        }
        if drag != nil { updateDropTarget() }
        setNeedsDisplay()
    }

    /// Rows whose content changed in place, found by id: the same rows in the same order (a publication that changed
    /// a few rows' titles or statuses). O(rows given): nothing else in the list is looked at. A changed row on screen
    /// lays out now (its height moves its neighbours, its tagged primitives animate); one off screen keeps its height
    /// until it shows. False, with nothing changed, when a row is not shown: apply a snapshot instead.
    @discardableResult
    public func update(rows: [ListRow], animated: Bool) -> Bool {
        var indices: [Int] = []
        indices.reserveCapacity(rows.count)
        for row in rows {
            guard let index = indexByID[row.id] else { return false }
            indices.append(index)
        }
        let anchor = anchorRow()
        var changedHeight = false
        var sync = 0
        for (row, index) in zip(rows, indices) {
            let section = items[index].sectionIndex
            let old = items[index].row
            items[index].row = row
            if items[index].isHeader {
                snapshot.sections[section].header = row
            } else if section < sectionRowStarts.count {
                snapshot.sections[section].rows[index - sectionRowStarts[section]] = row
            }
            guard old.contentHash != row.contentHash else { continue }
            counters.rowsUpdated += 1
            guard let cached = cache[row.id] else { continue }
            if lastDrawn[row.id] != nil || drag?.id == row.id {
                let display = Self.layout(row, presenter: presenter, context: context(for: row))
                counters.rowsLaidOut += 1
                sync += 1
                cache[row.id] = display
                if animated, !motion.reducedOrNone {
                    animatePrimitives(id: row.id, from: cached, to: display)
                } else if !animated {
                    animateParts(id: row.id, old: old, new: row, from: cached, to: display)
                }
                if Double(display.height) != geometry.heights.height(index) {
                    geometry.heights.set(index, Double(display.height))
                    changedHeight = true
                }
            } else {
                // Off screen: laid out again when it shows; its height until then is the old one.
                cache[row.id] = nil
            }
        }
        counters.syncLayouts += sync
        if changedHeight {
            scroller.contentHeight = contentHeight
            restoreAnchor(anchor)
        }
        if drag != nil { updateDropTarget() }
        setNeedsDisplay()
        return true
    }

    /// Each section's first row's index in the flattened rows (`ListSnapshot.flattened`).
    static func rowStarts(of snapshot: ListSnapshot) -> [Int] {
        var starts: [Int] = []
        starts.reserveCapacity(snapshot.sections.count)
        var index = 0
        for section in snapshot.sections {
            if section.header != nil { index += 1 }
            starts.append(index)
            if !section.isCollapsed { index += section.rows.count }
        }
        return starts
    }

    private func dropRemovedFromCache() {
        let index = indexByID
        if cache.count > items.count + 64 { cache = cache.filter { index.contains($0.key) } }
        rowMotion = rowMotion.filter { index.contains($0.key) }
    }

    private func anchorRow() -> (id: String, top: Double)? {
        guard !items.isEmpty, viewportHeight > 0 else { return nil }
        let offset = scroller.offset
        let (index, _) = geometry.heights.block(at: max(0, offset - contentInsetTop))
        var candidate = index
        // The first row whose bottom is below the top edge (and not the lifted one).
        while candidate < items.count, geometry.top(candidate) + geometry.heights.height(candidate) <= offset
            || drag?.index == candidate {
            candidate += 1
        }
        guard candidate < items.count else { return nil }
        return (items[candidate].row.id, geometry.top(candidate))
    }

    private func restoreAnchor(_ anchor: (id: String, top: Double)?) {
        guard let anchor, scroller.offset > scroller.minOffset + 0.5, let index = indexByID[anchor.id] else { return }
        scroller.shift(by: geometry.top(index) - anchor.top)
    }

    // MARK: Row state

    public func setSelection(_ ids: Set<String>, animated: Bool) {
        guard ids != selection else { return }
        let old = selection
        // The highlight springs from the old row's highlight to the new one's (single selection).
        if animated, old.count == 1, ids.count == 1, let from = old.first, let to = ids.first,
           let fromRect = highlightRect(.selection, id: from), let toRect = highlightRect(.selection, id: to) {
            selectionShift.x.animate(from: Double(fromRect.minX - toRect.minX), curve: motion.selection, now: now)
            selectionShift.y.animate(from: Double(fromRect.minY - toRect.minY), curve: motion.selection, now: now)
            selectionShift.w.animate(from: Double(fromRect.width - toRect.width), curve: motion.selection, now: now)
            selectionShift.h.animate(from: Double(fromRect.height - toRect.height), curve: motion.selection, now: now)
        } else {
            selectionShift = (ListAnimatedValue(0), ListAnimatedValue(0), ListAnimatedValue(0), ListAnimatedValue(0))
        }
        selection = ids
        for id in old.symmetricDifference(ids) { stateChanged(id) }
    }

    public func setHovered(_ id: String?) {
        guard id != hoveredID else { return }
        let old = hoveredID
        hoveredID = id
        if let old {
            var fade = hoverFade[old] ?? ListAnimatedValue(1)
            fade.animate(to: 0, curve: motion.hover, now: now)
            hoverFade[old] = fade
            stateChanged(old)
        }
        if let id {
            var fade = hoverFade[id] ?? ListAnimatedValue(0)
            fade.animate(to: 1, curve: motion.hover, now: now)
            hoverFade[id] = fade
            stateChanged(id)
        }
    }

    public func setPressed(_ id: String?) {
        guard id != pressedID else { return }
        let old = pressedID
        pressedID = id
        stateChanged(old)
        stateChanged(id)
    }

    /// The host overlays a text field on `id` (nil: rename ended). The row lays out with `.renaming`.
    public func setRenaming(_ id: String?) {
        guard id != renamingID else { return }
        let old = renamingID
        renamingID = id
        stateChanged(old)
        stateChanged(id)
    }

    /// Hides tagged primitives or named text of a row (the title under a rename field).
    public func setHidden(tags: Set<ListTag>, names: Set<String> = [], forRow id: String) {
        let all = tags.union(names.map(ListTag.text))
        if all.isEmpty { hidden[id] = nil } else { hidden[id] = all }
        setNeedsDisplay()
    }

    /// A row's state changed: it lays out again (animating its tagged primitives) at the next frame.
    private func stateChanged(_ id: String?) {
        if let id, lastDrawn[id] != nil, let index = indexByID[id] {
            let row = items[index].row
            if let cached = cache[id], cached.key != layoutKey(row) {
                let display = Self.layout(row, presenter: presenter, context: context(for: row))
                counters.rowsLaidOut += 1
                install(display, id: id, index: index, animated: true)
            }
        }
        setNeedsDisplay()
    }

    // MARK: Per-primitive motion

    /// A change applied without animation: the parts `partMotion` names animate, each on its own curve.
    private func animateParts(id: String, old: ListRow, new: ListRow, from: ListRowDisplay, to: ListRowDisplay) {
        guard !motion.reduced, let partMotion, old.contentHash != new.contentHash else { return }
        let parts = partMotion(old, new)
        guard !parts.isEmpty else { return }
        animatePrimitives(id: id, from: from, to: to, only: parts)
        partsStarted.insert(id)
    }

    /// `only`: these tags alone, each on its curve (`partMotion`); nil: every tag, on `motion`'s curves.
    private func animatePrimitives(id: String, from old: ListRowDisplay, to new: ListRowDisplay,
                                   only: [ListTag: ListCurve]? = nil) {
        guard old.key.width == new.key.width, old.key.scale == new.key.scale else { return }
        var oldTagged: [ListTag: Int] = [:]
        for (index, item) in old.items.enumerated() where item.tag != .none && oldTagged[item.tag] == nil {
            oldTagged[item.tag] = index
        }
        var newTagged: [ListTag: Int] = [:]
        for (index, item) in new.items.enumerated() where item.tag != .none && newTagged[item.tag] == nil {
            newTagged[item.tag] = index
        }
        guard !oldTagged.isEmpty || !newTagged.isEmpty else { return }
        var state = rowMotion[id] ?? RowMotion()
        for (tag, newItem) in newTagged {
            if let only, only[tag] == nil { continue }
            let curve = only?[tag] ?? motion.primitiveCurves[tag] ?? motion.primitive
            guard curve != .none else { continue }
            var primitive = state.primitives[tag] ?? PrimitiveMotion()
            if motion.closedForm { primitive.closedFormSettle = motion.springSettle }
            let target = new.items[newItem]
            if let oldItem = oldTagged[tag], motion.crossfades.contains(tag),
               !Self.sameContent(old, old.items[oldItem], new, target) {
                // New content: the old fades out where it was as the new fades in.
                var fading = FadingPrimitive(display: old, item: oldItem)
                fading.opacity.animate(to: 0, curve: curve, now: now)
                state.fading.append(fading)
                primitive.opacity.animate(from: 0, curve: curve, now: now)
            } else if let oldItem = oldTagged[tag] {
                let source = old.items[oldItem]
                let dx = Double(source.frame.minX - target.frame.minX) + primitive.dx.value
                let dy = Double(source.frame.minY - target.frame.minY) + primitive.dy.value
                let turn = Double(source.rotation - target.rotation) + primitive.rotation.value
                let fade = Double(source.opacity / max(0.0001, target.opacity)) * primitive.opacity.value
                if abs(dx) > 0.01 { primitive.dx.animate(from: dx, curve: curve, now: now) }
                if abs(dy) > 0.01 { primitive.dy.animate(from: dy, curve: curve, now: now) }
                if abs(turn) > 0.0001 { primitive.rotation.animate(from: turn, curve: curve, now: now) }
                if abs(fade - 1) > 0.001, target.opacity > 0 { primitive.opacity.animate(from: min(1, fade), curve: curve, now: now) }
            } else if !motion.instantAppears.contains(tag) {
                primitive.opacity.animate(from: 0, curve: curve, now: now)
                if let scale = motion.appearScales[tag] { primitive.scale.animate(from: Double(scale), curve: curve, now: now) }
            }
            if primitive.isAnimating { state.primitives[tag] = primitive }
        }
        for (tag, oldItem) in oldTagged where newTagged[tag] == nil {
            if let only, only[tag] == nil { continue }
            let curve = only?[tag] ?? motion.primitiveCurves[tag] ?? motion.primitive
            guard curve != .none else { continue }
            var fading = FadingPrimitive(display: old, item: oldItem)
            if motion.closedForm { fading.opacity.closedFormSettle = motion.springSettle }
            fading.opacity.animate(to: 0, curve: curve, now: now)
            if let scale = motion.appearScales[tag] { fading.scale.animate(to: Double(scale), curve: curve, now: now) }
            state.fading.append(fading)
        }
        rowMotion[id] = state
    }

    /// Whether two primitives show the same thing (a status line's words), wherever they sit.
    static func sameContent(_ a: ListRowDisplay, _ x: ListDrawItem, _ b: ListRowDisplay, _ y: ListDrawItem) -> Bool {
        guard x.kind == y.kind, x.symbol == y.symbol, x.imageKey == y.imageKey else { return false }
        guard x.kind == .glyphs else { return true }
        let first = a.glyphs[x.glyphRange.clamped(to: 0..<a.glyphs.count)]
        let second = b.glyphs[y.glyphRange.clamped(to: 0..<b.glyphs.count)]
        return first.elementsEqual(second) { $0.glyph == $1.glyph && $0.font == $1.font }
    }

    // MARK: Frames

    /// Whether something moves on its own (the frame loop must keep running): motion, or a spinner on screen.
    public var isAnimating: Bool { hasMotion || lastFrame.hasSpinner }

    /// Whether rows, primitives, highlights or the scroll offset are mid-animation (spinners aside).
    public var hasMotion: Bool {
        !rowMotion.isEmpty || !ghosts.isEmpty || !rowTracks.isEmpty || !bands.isEmpty || scroller.isAnimating || !hoverFade.isEmpty
            || selectionShift.x.isAnimating || selectionShift.y.isAnimating || selectionShift.w.isAnimating
            || selectionShift.h.isAnimating || drag?.isAnimating == true
    }

    /// Advances motion to `now` (seconds, any monotonic clock).
    public func advance(to time: Double) {
        // Events arrive between display-link ticks whose times are a frame ahead: never step back.
        guard time > now else { return }
        now = time
        scroller.step(now: now)
        for (id, var state) in rowMotion {
            if state.step(to: now) { rowMotion[id] = state } else { rowMotion[id] = nil }
        }
        ghosts = ghosts.compactMap { ghost in
            var ghost = ghost
            // An additive ghost (`ListLayoutEngine+Additive`) lives as long as its terms or its fold band.
            if ghost.track != nil { return pruneGhost(ghost, at: now) }
            let falling = ghost.dy.step(to: now)
            let moving = [ghost.dx.step(to: now), ghost.scale.step(to: now)].contains(true)
            return ghost.opacity.step(to: now) || moving || (ghost.lifted && falling) ? ghost : nil
        }
        pruneTracks(at: now)
        for (id, var fade) in hoverFade {
            // Settled fades drop out: a hovered row then shows its highlight fully, others none.
            if fade.step(to: now) { hoverFade[id] = fade } else { hoverFade[id] = nil }
        }
        selectionShift.x.step(to: now)
        selectionShift.y.step(to: now)
        selectionShift.w.step(to: now)
        selectionShift.h.step(to: now)
        drag?.step(to: now)
    }

    /// The viewport's row slots on the target layout, motion left out: what a UICollectionView's `visibleCells`
    /// report mid-animation, for a bench that compares the two. A row with no layout yet has an empty slot.
    public func targetSlots() -> [CGRect] {
        let offset = scroller.offset
        // The list's own heights: a row not laid out yet (just inserted, or patched off screen) still has its slot.
        return visibleRange(offset: offset, overscanFraction: 0).map { index in
            CGRect(x: 0, y: geometry.top(index) - offset, width: Double(width), height: geometry.heights.height(index))
        }
    }

    /// The visible rows' indices for an offset (viewport plus overscan), on the target layout.
    func visibleRange(offset: Double, overscanFraction: Double? = nil) -> Range<Int> {
        guard !items.isEmpty, viewportHeight > 0 else { return 0..<0 }
        let pad = viewportHeight * (overscanFraction ?? overscan) + (drag?.height ?? 0)
        let top = max(0, offset - pad - contentInsetTop)
        let bottom = offset + viewportHeight + pad - contentInsetTop
        let first = geometry.heights.block(at: top).index
        let last = geometry.heights.block(at: max(top, bottom)).index
        return first..<min(items.count, last + 1)
    }

    /// Lays out the rows the next frame shows (the overscanned range) now, so a presenter that lays a row out with its
    /// own views does it in the turn that changed the row, ahead of the host's commit; the frame then only places them.
    /// Laid out inside the display link's tick, the views a row was laid out with changed in a turn of their own, and
    /// the host committed and laid out its window a second time each frame (the Mac sidebar's n500 stream on cmux19:
    /// AppKit's display cycle 1,114 samples against 465 for its own views). Returns how many rows it laid out.
    @discardableResult
    public func layOutVisible() -> Int {
        var sync = 0
        _ = layOutRange(sync: &sync)
        counters.syncLayouts += sync
        return sync
    }

    /// Lays out the overscanned range; settles the offset if estimates above the anchor turned exact.
    private func layOutRange(sync: inout Int) -> Range<Int> {
        var range = visibleRange(offset: scroller.offset)
        for _ in 0..<3 {
            let anchor = anchorRow()
            for index in range { display(at: index, sync: &sync) }
            if let anchor, let index = indexByID[anchor.id] {
                let moved = geometry.top(index) - anchor.top
                if abs(moved) > 0.01 { scroller.shift(by: moved) }
            }
            let next = visibleRange(offset: scroller.offset)
            if next == range { break }
            range = next
        }
        return range
    }

    /// The frame `frame(at:)` would build, for a probe: the due frame stays due and the last frame and counters stay
    /// count as they were (rows it lays out stay laid out), so looking does not eat the frame the screen still owes (the r19 pins stills showed the rows 4 pt
    /// up because a probe had cleared `needsDisplay` before the scroll's frame was drawn).
    public func probeFrame(at time: Double) -> ListFrame {
        let due = needsDisplay, last = lastFrame, frames = counters.frames
        let probe = frame(at: time)
        lastFrame = last
        counters.frames = frames
        if due { needsDisplay = true }
        return probe
    }

    /// Builds the frame for `time`: advances motion, lays out what is about to show (on this thread only what the
    /// background has not done), and places every drawn row.
    public func frame(at time: Double) -> ListFrame {
        advance(to: time)
        needsDisplay = false
        counters.frames += 1
        var frame = ListFrame()
        frame.time = now
        frame.reducedMotion = motion.reduced
        frame.viewportSize = CGSize(width: width, height: viewportHeight)
        var sync = 0
        let range = layOutRange(sync: &sync)
        frame.offset = scroller.offset
        frame.contentHeight = contentHeight
        let offset = scroller.offset
        frame.visitedRows = range.count

        // Ghosts first (under everything), then rows, then the lifted row.
        // Additive motion is a function of time: a frame for an earlier time than the clock (a test, a late frame)
        // draws that time's terms.
        let bandRects = placeBands(offset: offset, at: time)
        for ghost in ghosts where !ghost.lifted {
            if let track = ghost.track {
                if let row = placeGhost(ghost, track: track, offset: offset, bands: bandRects, at: time) { frame.rows.append(row) }
                continue
            }
            let y = ghost.contentY + ghost.dy.value - offset
            guard y + Double(ghost.display.height) > 0, y < viewportHeight else { continue }
            frame.rows.append(ListVisibleRow(
                id: ghost.id, index: nil, row: nil, display: ghost.display, origin: CGPoint(x: ghost.dx.value, y: y),
                opacity: CGFloat(ghost.opacity.value * (previewedRows.contains(ghost.id) ? 0 : 1)),
                scale: CGFloat(ghost.scale.value), overrides: [:], fadingOut: [], hidden: [],
                isLifted: false, under: []))
        }
        var drawn: [String: Double] = [:]
        var placed = Set<String>()
        func place(_ index: Int) {
            let item = items[index]
            let id = item.row.id
            let isSource = drag?.id == id
            guard !placed.contains(id), !isSource || (dragKeepsSlots && dragSourceOpacity != nil) else { return }
            guard let display = cache[id] else {
                frame.blankRows += 1
                return
            }
            let state = rowMotion[id]
            let track = rowTracks[id]
            let y = geometry.top(index) - offset + (state?.dy.value ?? 0) + (track?.dy.value(at: time) ?? 0)
            guard y + Double(display.height) > 0, y < viewportHeight else { return }
            placed.insert(id)
            drawn[id] = y
            var visible = ListVisibleRow(
                id: id, index: index, row: item.row, display: display, origin: CGPoint(x: 0, y: y),
                opacity: CGFloat((state?.opacity.value ?? 1) * (track?.opacity.value(at: time) ?? 1)
                    * (isSource ? dragSourceOpacity ?? 1 : previewedRows.contains(id) ? 0 : 1)),
                scale: CGFloat(state?.scale.value ?? 1),
                overrides: [:], fadingOut: [], hidden: hidden[id] ?? [],
                isLifted: false, under: [])
            if let track { visible.clip = clip(of: track, top: y, bands: bandRects, at: time) }
            if let state {
                for (tag, primitive) in state.primitives {
                    visible.overrides[tag] = ListPrimitiveOverride(
                        dx: CGFloat(primitive.dx.value), dy: CGFloat(primitive.dy.value),
                        rotation: CGFloat(primitive.rotation.value), opacity: CGFloat(primitive.opacity.value),
                        scale: CGFloat(primitive.scale.value))
                }
                visible.fadingOut = state.fading.map {
                    ListFadingPrimitive(display: $0.display, item: $0.item, opacity: CGFloat($0.opacity.value),
                                        scale: CGFloat($0.scale.value))
                }
            }
            if display.hasSpinner { frame.hasSpinner = true }
            frame.rows.append(visible)
        }
        for index in range { place(index) }
        // Rows mid-move whose slot is off screen but which are still drawn on it.
        for id in rowMotion.keys where !placed.contains(id) {
            guard let index = indexByID[id] else { continue }
            if cache[id] == nil { display(at: index, sync: &sync) }
            place(index)
        }
        for id in rowTracks.keys where !placed.contains(id) {
            guard let index = indexByID[id] else { continue }
            if cache[id] == nil { display(at: index, sync: &sync) }
            place(index)
        }
        if let lifted = drag, !dragPreviewIsSystems, let index = indexByID[lifted.id] {
            let display = self.display(at: index, sync: &sync)
            let y = lifted.pointer.y - lifted.grab.y
            let scale = CGFloat(lifted.scale.value)
            var row = ListVisibleRow(
                id: lifted.id, index: index, row: items[index].row, display: display,
                origin: CGPoint(x: lifted.pointer.x - lifted.grab.x, y: y), opacity: CGFloat(lifted.opacity.value),
                scale: scale, overrides: [:], fadingOut: [], hidden: hidden[lifted.id] ?? [],
                isLifted: true, under: [])
            let strength = Float(lifted.shadow.value)
            if strength > 0.001 { row.under = [liftShadow(height: display.height, strength: strength)] }
            if display.hasSpinner { frame.hasSpinner = true }
            frame.rows.append(row)
        }
        // A landing row over everything, as lifted.
        for ghost in ghosts where ghost.lifted {
            let y = ghost.contentY + ghost.dy.value - offset
            guard y + Double(ghost.display.height) > 0, y < viewportHeight else { continue }
            var row = ListVisibleRow(
                id: ghost.id, index: nil, row: nil, display: ghost.display, origin: CGPoint(x: ghost.dx.value, y: y),
                opacity: CGFloat(ghost.opacity.value), scale: CGFloat(ghost.scale.value), overrides: [:], fadingOut: [],
                hidden: [], isLifted: true, under: [])
            row.under = [liftShadow(height: ghost.display.height, strength: 1)]
            if ghost.display.hasSpinner { frame.hasSpinner = true }
            frame.rows.append(row)
        }
        frame.highlights = placeHighlights(frame.rows)
        if var mark = contentMark {
            mark.frame = mark.frame.offsetBy(dx: 0, dy: -CGFloat(scroller.offset))
            frame.marks = [ListPlacedHighlight(kind: .dropTarget, rowID: "", highlight: mark, opacity: 1)]
        }
        frame.syncLayouts = sync
        counters.syncLayouts += sync
        if frame.blankRows > 0 { counters.blankFrames += 1 }
        lastDrawn = drawn
        lastFrame = frame
        trimCache(around: range)
        if backgroundLayout { prefetch(around: range) }
        return frame
    }

    /// The lift's shadow under a lifted row `height` tall, at `strength` of its colour.
    private func liftShadow(height: CGFloat, strength: Float) -> ListDrawItem {
        let shadow = motion.liftShadow
        var item = ListDrawItem(kind: .shadow, frame: CGRect(x: 0, y: shadow.offsetY, width: width, height: height),
                                color: shadow.color.withAlpha(shadow.color.a * strength))
        item.radius = shadow.radius
        item.blur = shadow.blur
        return item
    }

    private func placeHighlights(_ rows: [ListVisibleRow]) -> [ListPlacedHighlight] {
        var placed: [ListPlacedHighlight] = []
        for row in rows where row.index != nil {
            guard let item = row.row else { continue }
            let size = CGSize(width: row.display.key.width, height: row.display.height)
            let context = self.context(for: item)
            let hover = hoverFade[row.id]?.value ?? (hoveredID == row.id ? 1 : 0)
            if hover > 0.001, !row.isLifted,
               var highlight = presenter.highlight(.hover, for: item, size: size, context: context) {
                highlight.frame = highlight.frame.offsetBy(dx: row.origin.x, dy: row.origin.y)
                placed.append(ListPlacedHighlight(kind: .hover, rowID: row.id, highlight: highlight,
                                                  opacity: CGFloat(hover) * row.opacity))
            }
            if selection.contains(row.id), !row.isLifted,
               var highlight = presenter.highlight(.selection, for: item, size: size, context: context) {
                var frame = highlight.frame.offsetBy(dx: row.origin.x, dy: row.origin.y)
                if selection.count == 1 {
                    frame.origin.x += CGFloat(selectionShift.x.value)
                    frame.origin.y += CGFloat(selectionShift.y.value)
                    frame.size.width += CGFloat(selectionShift.w.value)
                    frame.size.height += CGFloat(selectionShift.h.value)
                }
                highlight.frame = frame
                placed.append(ListPlacedHighlight(kind: .selection, rowID: row.id, highlight: highlight,
                                                  opacity: row.opacity))
            }
            if drag?.target?.intoRowID == row.id,
               var highlight = presenter.highlight(.dropTarget, for: item, size: size, context: context) {
                highlight.frame = highlight.frame.offsetBy(dx: row.origin.x, dy: row.origin.y)
                placed.append(ListPlacedHighlight(kind: .dropTarget, rowID: row.id, highlight: highlight, opacity: 1))
            }
        }
        return placed
    }

    /// A highlight's rect in viewport coordinates for a drawn row.
    private func highlightRect(_ kind: ListHighlightKind, id: String) -> CGRect? {
        guard let row = lastFrame.rows.first(where: { $0.id == id && $0.index != nil }), let item = row.row,
              let highlight = presenter.highlight(kind, for: item,
                                                  size: CGSize(width: row.display.key.width, height: row.display.height),
                                                  context: context(for: item)) else { return nil }
        return highlight.frame.offsetBy(dx: row.origin.x, dy: row.origin.y)
    }

    private func trimCache(around range: Range<Int>) {
        guard cache.count > cacheLimit else { return }
        let keepFrom = max(0, range.lowerBound - cacheLimit / 4), keepTo = min(items.count, range.upperBound + cacheLimit / 4)
        cache = cache.filter { entry in
            guard let index = indexByID[entry.key] else { return false }
            return index >= keepFrom && index < keepTo
        }
    }

    // MARK: Background layout

    private func prefetch(around range: Range<Int>) {
        guard !items.isEmpty, viewportHeight > 0 else { return }
        let ahead = viewportHeight * prefetchScreens
        let top = geometry.heights.block(at: max(0, scroller.offset - ahead - contentInsetTop)).index
        let bottom = geometry.heights.block(at: scroller.offset + viewportHeight + ahead).index
        var jobs: [(ListRow, ListLayoutContext)] = []
        // Nearest first: below the viewport, then above.
        let order = Array(range.upperBound..<min(items.count, bottom + 1))
            + Array((top..<range.lowerBound).reversed())
        for index in order {
            let row = items[index].row
            guard !inFlight.contains(row.id) else { continue }
            let key = layoutKey(row)
            if let cached = cache[row.id], cached.key == key { continue }
            inFlight.insert(row.id)
            jobs.append((row, context(for: row)))
            if jobs.count >= 48 { break }
        }
        guard !jobs.isEmpty else { return }
        let presenter = presenter
        queue.async { [weak self] in
            let displays = jobs.map { (row: $0.0, display: Self.layout($0.0, presenter: presenter, context: $0.1)) }
            DispatchQueue.main.async {
                self?.landBackground(displays)
            }
        }
    }

    private func landBackground(_ displays: [(row: ListRow, display: ListRowDisplay)]) {
        var landed = false
        // A row at or above the last drawn one can move what is on screen; rows below it cannot.
        let lastDrawnIndex = lastFrame.rows.compactMap(\.index).max()
        var onScreen = false
        let anchor = anchorRow()
        defer { if landed { restoreAnchor(anchor) } }
        for (row, display) in displays {
            inFlight.remove(row.id)
            guard let index = indexByID[row.id], items[index].row.contentHash == row.contentHash,
                  display.key == layoutKey(items[index].row) else { continue }
            if let cached = cache[row.id], cached.key == display.key { continue }
            counters.rowsLaidOut += 1
            counters.backgroundLayouts += 1
            install(display, id: row.id, index: index, animated: false)
            landed = true
            if lastDrawnIndex.map({ index <= $0 }) ?? true { onScreen = true }
        }
        guard landed else { return }
        // A frame for rows nobody sees costs a whole frame's build and present (the iPhone list's open: its
        // second frame, about 1.5 ms of main thread, 2026-12-22).
        if onScreen || onGeometryChanged == nil {
            setNeedsDisplay()
        } else {
            counters.landingsOffScreen += 1
            onGeometryChanged?()
        }
    }

    // MARK: Scrolling

    public var offset: Double { scroller.offset }

    /// Sets the offset as UIScrollView reports it (overscroll included).
    public func setOffset(_ offset: Double) {
        guard offset != scroller.offset else { return }
        scroller.setOffset(offset)
        setNeedsDisplay()
    }

    public func scroll(by delta: Double, phase: ListScrollPhase) {
        scroller.scroll(by: delta, phase: phase, now: now, spring: motion.scroll)
        setNeedsDisplay()
    }

    public enum ScrollPosition: Sendable { case top, center, bottom, nearest }

    /// Scrolls so `id` shows (nil: not in the list), in the part of the viewport the content insets leave clear (the
    /// bars over an iPhone list), as UIKit's scroll positions do: at `.top` the row sits under the top bar, not
    /// behind it, and at `.bottom` over the bottom one.
    @discardableResult
    public func scrollToRow(_ id: String, position: ScrollPosition = .nearest, animated: Bool) -> Bool {
        guard let index = indexByID[id] else { return false }
        let top = geometry.top(index), height = geometry.heights.height(index)
        let clearTop = contentInsetTop, clearHeight = max(0, viewportHeight - contentInsetTop - contentInsetBottom)
        let target: Double
        switch position {
        case .top: target = top - clearTop
        case .center: target = top + height / 2 - clearTop - clearHeight / 2
        case .bottom: target = top + height - clearTop - clearHeight
        case .nearest:
            if top - clearTop < scroller.offset {
                target = top - clearTop
            } else if top + height > scroller.offset + clearTop + clearHeight {
                target = top + height - clearTop - clearHeight
            } else { return true }
        }
        scroller.scroll(to: target, animated: animated && !motion.reducedOrNone, now: now, spring: motion.scroll)
        setNeedsDisplay()
        return true
    }

    // MARK: Hit testing

    public func index(of id: String) -> Int? { indexByID[id] }

    /// A row's slot in viewport coordinates, drawn or not: where VoiceOver finds a row off screen.
    public func slotFrame(_ index: Int) -> CGRect? {
        guard items.indices.contains(index) else { return nil }
        return CGRect(x: 0, y: geometry.top(index) - offset, width: Double(width), height: geometry.heights.height(index))
    }

    /// The rows from `above` points over the viewport's top to `below` points under its bottom, by index (a drag's
    /// gap not counted): what a host makes ready ahead of the screen.
    public func indices(above: Double, below: Double) -> Range<Int> {
        guard !items.isEmpty else { return 0..<0 }
        let top = scroller.offset - contentInsetTop
        let first = geometry.heights.block(at: max(0, top - above)).index
        let last = geometry.heights.block(at: max(0, top + viewportHeight + below)).index
        return min(first, items.count - 1)..<min(items.count, last + 1)
    }
    public func item(_ id: String) -> ListItem? { indexByID[id].map { items[$0] } }

    /// The row drawn at a viewport point (the lifted row and rows fading out are not hit).
    public func row(at point: CGPoint) -> ListVisibleRow? {
        lastFrame.rows.last { $0.index != nil && !$0.isLifted && $0.frame.contains(point) }
    }

    /// The named region of a row at a viewport point.
    public func region(at point: CGPoint) -> (row: ListVisibleRow, region: ListHitRegion)? {
        guard let row = row(at: point) else { return nil }
        let local = CGPoint(x: point.x - row.origin.x, y: point.y - row.origin.y)
        guard let region = row.display.regions.last(where: { $0.frame.contains(local) }) else { return nil }
        return (row, region)
    }

    /// A named text frame of a row in viewport coordinates (where the host's rename field goes).
    public func textFrame(_ name: String, ofRow id: String) -> CGRect? {
        guard let row = lastFrame.rows.first(where: { $0.id == id && $0.index != nil }),
              let frame = row.display.textFrames[name] else { return nil }
        return frame.offsetBy(dx: row.origin.x, dy: row.origin.y)
    }

    /// Every drawn row's frame in viewport coordinates, in list order (accessibility).
    public var drawnRows: [ListVisibleRow] {
        lastFrame.rows.filter { $0.index != nil }.sorted { ($0.index ?? 0) < ($1.index ?? 0) }
    }

    // MARK: Drag

    struct DragState {
        var id: String
        var index: Int
        var height: Double
        /// Where in the row the pointer holds it, and the pointer, viewport coordinates.
        var grab: CGPoint
        var pointer: CGPoint
        var target: ListDropTarget?
        /// Where the gap is open (an index into the rows without the dragged one): the last accepted slot.
        var gap: Int?
        var scale = ListAnimatedValue(1)
        var opacity = ListAnimatedValue(1)
        var shadow = ListAnimatedValue(0)

        var isAnimating: Bool { scale.isAnimating || opacity.isAnimating || shadow.isAnimating }
        mutating func step(to now: Double) {
            scale.step(to: now)
            opacity.step(to: now)
            shadow.step(to: now)
        }
    }

    public var isDragging: Bool { drag != nil }
    /// The pointer of the drag in progress (viewport coordinates).
    public var dragPointer: CGPoint? { drag?.pointer }
    public var draggedRowID: String? { drag?.id }
    public var dropTarget: ListDropTarget? { drag?.target }

    /// Lifts the row at `point` (viewport). Returns false when there is none or the host refuses.
    @discardableResult
    /// `alreadyLifted`: the row shows lifted at once (scale, opacity, shadow), with no lift of its own: the system's
    /// menu preview lifted it in place before the drag began, as it lifts a UICollectionView's cell. The phone's
    /// lifted row ran the engine's lift again once the finger had moved (the folded-group clip at 1d8ad998: nine frames
    /// of it settling over the header, where the UIKit list's preview arrived lifted).
    public func beginDrag(rowID id: String, at point: CGPoint, alreadyLifted: Bool = false) -> Bool {
        dragIsOutside = false
        guard drag == nil, let index = indexByID[id], let drawn = lastFrame.rows.first(where: { $0.id == id && $0.index != nil }) else {
            return false
        }
        let row = items[index].row
        guard dragDelegate?.listCanDrag(row) ?? row.isDraggable else { return false }
        droppedLanding = nil
        let captured = capturePositions()
        var state = DragState(id: id, index: index, height: geometry.heights.height(index),
                              grab: CGPoint(x: point.x - drawn.origin.x, y: point.y - drawn.origin.y), pointer: point)
        if alreadyLifted {
            state.scale.set(Double(motion.liftScale))
            state.opacity.set(Double(motion.liftOpacity))
            state.shadow.set(1)
        } else {
            state.scale.animate(to: Double(motion.liftScale), curve: motion.lift, now: now)
            state.opacity.animate(to: Double(motion.liftOpacity), curve: motion.lift, now: now)
            state.shadow.animate(to: 1, curve: motion.lift, now: now)
        }
        // The gap stays where the row was until the pointer proposes another slot.
        state.gap = index
        drag = state
        rowMotion[id] = nil
        geometry.drag = dragKeepsSlots ? nil : (index, state.height, index)
        stateChanged(id)
        flip(from: captured)
        return true
    }

    /// Moves the lifted row's pointer (viewport). Returns the drop target it now proposes (nil: none).
    @discardableResult
    public func moveDrag(to point: CGPoint) -> ListDropTarget? {
        guard var state = drag else { return nil }
        state.pointer = point
        drag = state
        dragIsOutside = false
        updateDropTarget()
        setNeedsDisplay()
        return drag?.target
    }

    /// Whether the drag's finger is off the list (`dragExited()`), until it moves over it again (`moveDrag`).
    public private(set) var dragIsOutside = false

    /// The finger left the list (over a view laid on it: the phone's composer or a bar), as a drop session exits a
    /// collection view: no place, no autoscroll, and letting go there puts the row back, until the finger is over the
    /// list again (`moveDrag`). The UIKit Workspaces list's autoscroll stopped as the finger reached the composer and
    /// its row went back; the Metal list kept the last pointer in the band and scrolled to the list's end
    /// (WorkspacesMetalParityUITests at 669787e2).
    public func dragExited() {
        guard let state = drag, !dragIsOutside else { return }
        dragIsOutside = true
        if state.target != nil {
            let captured = capturePositions()
            let oldInto = state.target?.intoRowID
            drag?.target = nil
            if let oldInto { stateChanged(oldInto) }
            flip(from: captured)
        }
        dragDelegate?.listDragExited(items[state.index].row)
        setNeedsDisplay()
    }

    /// The finger off the list moved: the lifted row follows it (as the system's preview does), with no place.
    public func moveDragOutside(to point: CGPoint) {
        guard dragIsOutside, drag != nil else { return }
        drag?.pointer = point
        setNeedsDisplay()
    }

    /// One frame of autoscroll while dragging (the pointer near or past an edge). Returns whether it scrolled.
    @discardableResult
    public func autoscroll(frameSeconds: Double) -> Bool {
        guard let state = drag, !dragIsOutside else { return false }
        let velocity: Double
        if let band = autoscrollBand {
            velocity = Double(ListDragMath.autoscrollVelocity(
                pointerY: state.pointer.y, visibleTop: CGFloat(contentInsetTop),
                visibleBottom: CGFloat(viewportHeight - contentInsetBottom), band: band))
        } else {
            velocity = Double(ListDragMath.autoscrollVelocity(pointerY: state.pointer.y,
                                                              viewportHeight: CGFloat(viewportHeight)))
        }
        guard velocity != 0 else { return false }
        let before = scroller.offset
        let target = min(max(before + velocity * frameSeconds, scroller.minOffset), scroller.maxOffset)
        guard target != before else { return false }
        scroller.shift(by: target - before)
        updateDropTarget()
        setNeedsDisplay()
        return true
    }

    /// The proposal under the lifted row's centre, on the layout without the dragged row (so the gap opening never
    /// moves the proposal under a still pointer).
    public func proposal(forDraggedCenterY viewportY: Double) -> (proposal: ListDropProposal, overIndex: Int)? {
        guard let state = drag, items.count > 1 else { return nil }
        let y = viewportY + scroller.offset - contentInsetTop
        let dragTop = geometry.heights.top(state.index)
        // Rows after the dragged one sit `height` higher without it (unless every row keeps its slot).
        var original = !dragKeepsSlots && y >= dragTop ? y + state.height : y
        original = min(max(0, original), max(0, geometry.heights.total - 0.001))
        var index = geometry.heights.block(at: original).index
        if dragKeepsSlots, index == state.index {
            // Over its own empty slot: the gap at its own place, named by the row above in the slot's upper half and
            // the row below in its lower half.
            let fraction = (original - dragTop) / max(1, state.height)
            if fraction < 0.5, index > 0 { return (ListDropProposal(rowID: items[index - 1].row.id, region: .after), index - 1) }
            if index + 1 < items.count { return (ListDropProposal(rowID: items[index + 1].row.id, region: .before), index) }
            return index > 0 ? (ListDropProposal(rowID: items[index - 1].row.id, region: .after), index - 1) : nil
        }
        if index == state.index { index = min(items.count - 1, index + 1) }
        if index == state.index { return nil }
        let top = geometry.heights.top(index)
        let height = max(1, geometry.heights.height(index))
        let fraction = CGFloat((original - top) / height)
        let item = items[index]
        let band = item.row.acceptsInto
            ? dragDelegate?.listIntoBand(for: item, holding: state.target?.intoRowID == item.row.id) ?? ListDragMath.intoBand
            : ListDragMath.intoBand
        let region = ListDragMath.region(fraction: fraction, acceptsInto: item.row.acceptsInto, band: band)
        let remaining = index < state.index ? index : index - 1
        return (ListDropProposal(rowID: item.row.id, region: region), remaining)
    }

    private func updateDropTarget() {
        guard let state = drag, !dragIsOutside else { return }
        // The finger on a still layout (as a collection view's drop session reads it), else the lifted row's centre.
        let center = dragKeepsSlots ? Double(state.pointer.y) : Double(state.pointer.y - state.grab.y) + state.height / 2
        var target: ListDropTarget?
        if let (proposal, _) = proposal(forDraggedCenterY: center) {
            let dragged = items[state.index]
            if let overIndex = indexByID[proposal.rowID] {
                let accepted = dragDelegate.map { $0.listValidateDrop(proposal, dragging: dragged, over: items[overIndex]) }
                    ?? proposal
                if let accepted, let acceptedIndex = indexByID[accepted.rowID], acceptedIndex != state.index {
                    let remaining = acceptedIndex < state.index ? acceptedIndex : acceptedIndex - 1
                    let previousIndex = remaining - 1 < state.index ? remaining - 1 : remaining
                    let previous = previousIndex >= 0 && previousIndex != state.index ? items[previousIndex] : nil
                    target = ListDragMath.target(for: accepted, overIndex: remaining, over: items[acceptedIndex],
                                                 previous: previous)
                }
            }
        }
        guard target != state.target else { return }
        let captured = capturePositions()
        let oldInto = state.target?.intoRowID
        drag?.target = target
        // A refused place keeps the gap at the last accepted slot (dropping there cancels).
        if let target { drag?.gap = target.insertionIndex }
        geometry.drag = dragKeepsSlots ? nil : (state.index, state.height, drag?.gap)
        if let oldInto { stateChanged(oldInto) }
        if let into = target?.intoRowID { stateChanged(into) }
        flip(from: captured)
    }

    /// Called inside `listPerformDrop`, before the host applies a snapshot without the dropped row (a drop into a
    /// folded group): the row flies from the finger into the box inside row `rowID` (its slot inset by `insetX` at
    /// each side and `insetY` at top and bottom, after the apply), shrinking to fit it and fading, as a collection
    /// view's `drop(_:intoItemAt:rect:)` lands its preview. Without it such a row was gone in the drop's frame.
    public func landDroppedRow(into rowID: String, insetX: Double, insetY: Double) {
        guard let settle else { return }
        droppedLanding = (settle.id, rowID, insetX, insetY)
        settleInto = (rowID, insetX, insetY)
    }

    private func land(_ settling: (id: String, viewportY: Double, scale: Double), display: ListRowDisplay,
                      into: (id: String, insetX: Double, insetY: Double), offset: Double) {
        guard let index = indexByID[into.id] else { return }
        let top = geometry.top(index), height = geometry.heights.height(index)
        let box = CGRect(x: into.insetX, y: top + into.insetY, width: max(1, Double(width) - 2 * into.insetX),
                         height: max(1, height - 2 * into.insetY))
        let w = Double(display.key.width), h = Double(display.height)
        guard w > 0, h > 0 else { return }
        let fit = min(Double(box.width) / w, Double(box.height) / h, 1)
        var ghost = Ghost(id: settling.id, display: display, contentY: settling.viewportY + offset)
        ghost.lands = true
        ghost.dx.set(settleX)
        ghost.scale.set(settling.scale)
        ghost.dy.animate(to: Double(box.midY) - (ghost.contentY + h / 2), curve: motion.settle, now: now)
        ghost.dx.animate(to: Double(box.midX) - w / 2, curve: motion.settle, now: now)
        ghost.scale.animate(to: fit, curve: motion.settle, now: now)
        // Opaque all the way, as the collection view's drop preview: a row fading as it flew showed the header under
        // it through its text (the folded-group clip at f12c7d8f: two tall merged lines).
        ghost.lifted = true
        ghosts.append(ghost)
        rowMotion[settling.id] = nil
    }

    /// Ends the drag. With `drop` and an accepted target the host's `listPerformDrop` runs (and is expected to
    /// apply the moved snapshot, during which the row settles into its new slot); otherwise the row settles back.
    public func endDrag(drop: Bool) {
        guard let state = drag else { return }
        dragIsOutside = false
        let row = items[state.index].row
        settle = (state.id, Double(state.pointer.y - state.grab.y), state.scale.value)
        settleX = Double(state.pointer.x - state.grab.x)
        settleInto = nil
        settleDisplay = lastFrame.rows.first { $0.isLifted && $0.id == state.id }?.display
        if drop, let target = state.target {
            dragDelegate?.listPerformDrop(row, at: target)
        } else {
            dragDelegate?.listDragCancelled(row)
        }
        // No snapshot came (cancelled, refused, or the host applies one later): the row settles back now.
        guard let pending = settle else { return }
        settle = nil
        settleInto = nil
        let captured = capturePositions()
        drag = nil
        geometry.drag = nil
        if !dragPreviewIsSystems, let index = indexByID[pending.id] {
            startSettle(id: pending.id, index: index, fromViewportY: pending.viewportY, scale: pending.scale)
        }
        stateChanged(state.id)
        if let into = state.target?.intoRowID { stateChanged(into) }
        flip(from: captured)
    }

    private func startSettle(id: String, index: Int, fromViewportY: Double, scale: Double) {
        var state = rowMotion[id] ?? RowMotion()
        let newY = geometry.top(index) - scroller.offset
        state.dy.animate(from: fromViewportY - newY, curve: motion.settle, now: now)
        if scale != 1 { state.scale.animate(from: scale, curve: motion.settle, now: now) }
        rowMotion[id] = state
    }

    /// The viewport y of every drawn row as drawn now (FLIP's "first").
    private func capturePositions() -> [String: Double] {
        var positions: [String: Double] = [:]
        for row in lastFrame.rows where row.index != nil && !row.isLifted {
            guard let index = indexByID[row.id] else { continue }
            positions[row.id] = geometry.top(index) - scroller.offset + (rowMotion[row.id]?.dy.value ?? 0)
        }
        return positions
    }

    /// Animates every captured row from its captured position to its slot now (FLIP's "invert, play").
    private func flip(from captured: [String: Double]) {
        for (id, oldY) in captured {
            guard let index = indexByID[id], drag?.id != id else { continue }
            let newY = geometry.top(index) - scroller.offset
            let delta = oldY - newY
            if abs(delta) < 0.25 && rowMotion[id] == nil { continue }
            var state = rowMotion[id] ?? RowMotion()
            state.dy.animate(from: delta, curve: motion.move, now: now)
            rowMotion[id] = state
        }
        setNeedsDisplay()
    }

}
