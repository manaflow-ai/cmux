import AppKit
import CmuxNextDesign
import QuartzCore

/// One internal drag reorder in the workspace list (`SidebarListView.Drag`):
/// the lifted rows, the card, and the slot or row the drop would take.
final class SidebarListDrag {
    let payload: DragPayload
    let grabbedKey: SidebarRowKey
    /// The workspace of the group's one row this group drag was lifted from (`SidebarLayout+SoleMember`): in the
    /// sidebar the row moves its group, out of it (a pane, another window) it is that workspace, as its member row was.
    var standingWorkspace: WorkspaceID?
    /// Keys hidden while dragging (the lifted rows).
    let hiddenKeys: Set<SidebarRowKey>
    var grabOffsetY: CGFloat
    /// Press x from the row's leading edge; with `grabOffsetY`, the
    /// point a window-drag hand-off keeps under the pointer.
    var grabOffsetX: CGFloat = 0
    let gapHeight: CGFloat
    let lift: DragLiftView
    /// A lifted group's rows on the card (`SidebarLiftBlockView`): each gets its view when it can first be seen.
    var liftBlock: SidebarLiftBlockView?
    /// Rows the drag's look brought into the window still wait for a view (`SidebarListView.showLookRows`), and the
    /// pass that gives the drag's waiting rows their views is on its way (`SidebarListView.fillDragRows`).
    var lookRowsWait = false, fillScheduled = false
    /// The drag's first look, its lift's, was shown. The rows that one brings into the window stand where the lifted
    /// rows were drawn a frame before: they take those rows' views and are whole at once (`SidebarListView.showLookRows`).
    var lookShown = false
    /// A workspace card's head row height (`head`, its first lifted row):
    /// the card may carry more rows below it, but drops resolve against the
    /// head alone, as for a one-row card, so its centre can still reach a
    /// row's onto band (cx-ikxz).
    var headHeight: CGFloat?
    /// A dragged group's drag (`SidebarGroupDrag`): the frozen base, the capped card and its slot. Nil for every
    /// other drag; a group drag always has one (`SidebarListView.beginGroupDrag`).
    var group: SidebarGroupDrag?
    /// The card as drops see it: the head row of a workspace card.
    var probeCard: CGRect {
        var card = lift.frame
        if let headHeight { card.size.height = min(card.height, headHeight) }
        return card
    }
    /// The top section the rows would join (drop-to-pin), while the
    /// pointer is over the band above the list; the list keeps its order.
    var pinTarget: SidebarRegionDrop?
    /// The empty sections whose drop zone the drag can open, made at the lift, and the one it opened (a document
    /// section id; `SidebarDocStore.pinnedSection` for Pinned, on the document or not) (`SidebarEmptyZones`).
    var zones: [SidebarEmptyZones.Zone] = []
    var openZone: String?
    /// The drag empties the list's Pinned: its header and zone stay for the whole drag, so it can go back there.
    var keepsPinned = false
    var target: DropTarget? {
        didSet { if case let .position(position)? = target { lastPosition = position } }
    }
    /// The last slot: while the card is over a row's middle
    /// (`ontoWorkspace`), the list keeps showing it, so nothing moves.
    private(set) var lastPosition: DropPosition?
    var lastWindowPoint: NSPoint = .zero
    /// The list structure (`SidebarModel.sectionsRevision`) the pointer's last move read its drop against; nil before
    /// the first move. A change of the rows under a still pointer leaves it behind (`SidebarListView.rebaseRowDrag`).
    var readRevision: UInt64?
    /// A workspace drag's onto band (sticky edges).
    var band = SidebarGroupBand()
    /// Where the dragged workspaces started (what Cmd-Z puts them back to).
    var origin: DropPosition?
    /// The row a drop grouped with: its new group renames in place once the drag has landed and the rows have settled.
    var renameOnLand: WorkspaceID?
    /// The last pointer y in the list and the drag's vertical direction.
    var lastY: CGFloat = 0, movingUp = false
    /// The sidebar document's drag (sidebar-v2 S5): the moved items, the
    /// acceptance table from the drag's one `drag_begin`, the geometry over
    /// the list without the dragged rows, and the move a drop makes.
    var docItems: [String]?
    var docAcceptance: [String: SidebarDocAcceptance] = [:]
    var docGeometry: SidebarDocDragGeometry?
    /// A lone chat's row: the machines its Move to… reaches (`SidebarModel.chatMoveTargets`), read once at the
    /// drag's begin, and the slot on one of them the pointer is over, which the document refuses (another machine)
    /// and the drop sends as a `.reorder` the chat move takes.
    var chatMoveTargets: [MachineID] = []
    var chatMove: DropPosition?
    /// The list structure (`SidebarModel.sectionsRevision`) `docGeometry` was built for.
    var geometryRevision: UInt64 = 0
    var docTarget: SidebarDocTarget? {
        didSet { if docTarget != oldValue { docTargetChangedUp = movingUp } }
    }
    /// The last resolved drop of a held group drag (disambiguates Pinned vs Unpinned on the divider seam slot).
    var groupDrop: SidebarGroupDrag.Drop?
    /// Initial pin presentations of lifted workspace row(s) at drag begin (used for live drag-card pin preview and cancel revert).
    var initialRowPins: [WorkspaceID: WorkspacePinPresentation] = [:]
    /// Initial pinned state of a lifted group header at drag begin (used for live drag-card pin preview and cancel revert).
    var initialGroupPinned = false
    /// Whether the drag was moving up when `docTarget` last changed: a move the other way turns back (`SidebarDragGeometry.edgeY`).
    private(set) var docTargetChangedUp: Bool?
    /// The drag looked for its own place once (`SidebarListView.holdOrigin`), found or not.
    var askedOrigin = false
    /// The place the rows came from, as `hold(origin:)` took it. The hit geometry is made again when the rows change
    /// under the held drag, and is named this place again (`SidebarListView.keepHome`).
    private(set) var home: SidebarDocTarget?
    /// Holds the place the rows came from as the drag's document target before its first move. It is no change of
    /// target: nothing has turned back yet, so the first move meets no turning-back margin.
    func hold(origin target: SidebarDocTarget) {
        docTarget = target
        docTargetChangedUp = nil
        home = target
    }
    /// The pointer is beside the sidebar with an item the App removes there (`holdsDragOut`): a release removes it.
    var removesOnDrop = false
    /// A drag of an item a list block draws (a Pinned or custom tile or row): its section and item.
    var tileSource: (section: String, item: LayoutItemID)?
    /// The region whose tile holds the press (it keeps the view until the release).
    weak var tileRegion: SidebarRegionView?
    /// Where the drop opens a gap in a block (a tile section): the section and the index among its items.
    var blockTarget: SidebarBlockGap?
    /// Each block's laid-out items without the dragged one, at the drag's begin (its hit test's base).
    var blockBases: [String: SidebarRegionLayout] = [:]
    /// The open block gap as the row rule reads it (`SidebarListView.rowGap`), laid out once per gap; `rows` is nil for a gap among tiles.
    var blockGapShape: (gap: SidebarBlockGap, rows: SidebarRowGap?)?
    /// The lifted card's shape as a list row (list coordinates; x and size):
    /// a row drag's own row, a tile drag's row look. The card morphs to it
    /// over the list and to a slot's shape over a block (`SidebarListView.morphLift`).
    var restFrame: CGRect = .zero
    /// The card is shaped as its list row; else as a block slot, and it follows the pointer on both axes.
    var restShaped = true
    /// One card drags only: a group keeps its block shape.
    var morphs = false
    /// The drag's base layout and drop rules, made once per row set and look (`SidebarListView.dragBase`), not per move;
    /// a workspace drag's look is spliced from it (`look`).
    var base: (key: SidebarDragBaseKey, layout: SidebarLayout, rules: DropResolver.DragRules?, look: SidebarDragLook?)?
    /// The last drop probe (debug.sidebar_rows "drop"): the card edge that
    /// decided, the row it hit in the base layout and where in that row.
    var probe: SidebarDropProbe?
    /// The dropped item's real views, invisible under the landing card until it is gone.
    var heldViews: [NSView] = []
    /// The list rows among `heldViews`, suppressed until the card is gone (a reload under the flight does not fade them in).
    var heldKeys: Set<SidebarRowKey> = []
    /// The model shows the drop (`landSettled`): until the card is gone, a later reload (the blocks reach the
    /// list after the rows) retargets it to the dropped item's frame then and holds the item's new views.
    var landsOnModel = false
    /// The landing's completion, kept for a retarget (only the last landing call's completion runs).
    var landingThen: (@MainActor () -> Void)?
    /// Where the landing card was when its flight began (or a retarget's began), so its whole path counts as under it.
    var flightStart: NSRect?
    /// A Pin or Unpin flight (`SidebarListView+PinFlight`): the workspace it carries, whether it goes into Pinned, and
    /// the card's pictures.
    var pinFlight: SidebarPinFlight?
    /// The trackpad tick each time the drop's slot moves (`SidebarDragSlot`, fed by every drag look).
    var haptics = DragReorderHaptics<SidebarDragSlot>(pattern: SidebarDragSlot.pattern)
    init(payload: DragPayload, grabbedKey: SidebarRowKey, hiddenKeys: Set<SidebarRowKey>, grabOffsetY: CGFloat, gapHeight: CGFloat, lift: DragLiftView, head: CGFloat? = nil,
         target: DropTarget?) {
        self.payload = payload
        self.grabbedKey = grabbedKey
        self.hiddenKeys = hiddenKeys
        self.grabOffsetY = grabOffsetY
        self.gapHeight = gapHeight
        self.lift = lift
        if case .workspaces = payload { headHeight = head }
        self.target = target
        if case let .position(position)? = target { lastPosition = position }
        origin = lastPosition
    }
    /// The drop for the card at `card` (list coordinates, as drawn over
    /// `displayed`), or nil to keep the last target; records the probe.
    /// Spec 1780d02: the card's centre decides over a loose row, the leading
    /// edge elsewhere (DropResolver.DragRules).
    /// `dropY` maps a card point (display y) to the y it drops at: the list's `dropY(_:)`, so a point on the stuck
    /// header drops on the header, not on the row its veil covers.
    func resolve(card: CGRect, displayed: SidebarLayout, base: SidebarLayout, rules: DropResolver.DragRules?,
                 dropY: (CGFloat) -> CGFloat = { $0 }) -> DropTarget?? {
        let leading = dropY(movingUp ? card.minY : card.maxY)
        let centre = dropY(card.midY)
        guard let resolved = rules?.resolve(centreY: centre, leadingY: leading, gapY: displayed.gapY, gapHeight: displayed.gapShift) else {
            noteProbe(nil, centre: centre, leading: leading, displayed: displayed, base: base)
            return nil
        }
        noteProbe(resolved.probe, centre: centre, leading: leading, displayed: displayed, base: base, target: resolved.target)
        return .some(resolved.target)
    }

    /// Records the drop probe (debug.sidebar_rows "drop"): the card point
    /// that decided (`used`, nil when none could), its row and zone.
    private func noteProbe(_ used: DropResolver.DragProbe?, centre: CGFloat, leading: CGFloat, displayed: SidebarLayout, base: SidebarLayout,
                   target: DropTarget? = nil) {
        let edge = used == .centre ? "centre" : (movingUp ? "top" : "bottom")
        let displayY = used == .centre ? centre : leading
        guard used != nil, let y = DropResolver.baseY(forDisplayY: displayY, gapY: displayed.gapY, gapHeight: displayed.gapShift) else {
            probe = SidebarDropProbe(edge: edge, displayY: displayY, target: self.target.map { String(describing: $0) })
            return
        }
        let hit = base.row(at: y)
        probe = SidebarDropProbe(edge: edge, displayY: displayY, baseY: y, row: hit.map { String(describing: $0.key) },
                                 fraction: hit.map { $0.height > 0 ? (y - $0.y) / $0.height : 0 },
                                 target: target.map { String(describing: $0) })
    }

    /// The rows changed under the held drag (`SidebarListView.rebaseRowDrag`): nothing has turned back among the rows
    /// the list shows now, so the read that follows meets no turning-back margin (the margin would keep a drop found
    /// among the rows before).
    func forgetTurn() { docTargetChangedUp = nil }

    @MainActor func isValid(in model: SidebarModel) -> Bool {
        switch payload {
        case let .workspaces(ids): ids.allSatisfy { model.workspace($0) != nil }
        case let .group(group): model.group(group) != nil
        case let .item(id): model.sections.contains { $0.nodes.contains { $0.listedItems.contains { $0.id == id } } }
            || (tileSource.flatMap { model.layout.section(LayoutSectionID($0.section)) }?.items.contains { $0.id.rawValue == id } ?? false)
        }
    }
}
