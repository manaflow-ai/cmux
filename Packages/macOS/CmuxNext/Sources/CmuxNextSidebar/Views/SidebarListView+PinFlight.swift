import AppKit
import CmuxNextDesign
import CmuxNextWakeups

// Pin and Unpin move the workspace's row to its new place (Lucas 2026-12-01: "we need to make the pinning animation
// smoother"). The row left the list and a new one opened and faded in at the top of the sidebar, with nothing moving
// between the two places, so the eye lost the row. Now a picture of the row flies from where it was to where it goes,
// on the landing spring a dropped card rides (`land`): Pin from its list slot up into Pinned, Unpin from Pinned back to
// its list slot. The card has no material or shadow: it is the row as it was, and it turns into the row as it lands
// as it starts to move (`SidebarPinFlightPictures`). Every entrypoint gets it (the row's pin button, the menus, the palette), since the list sees the
// change itself. One workspace at a time: a batch keeps the plain motion. Reduce Motion, or sidebar motion off: none.
//
// The model reaches the list in two reloads, the rows and then the blocks a layout pass later (`followLanding`), in
// either order. So the flight starts at the first one, with its card standing on the row, and lands once the new place
// is drawn: for Pin, the row is gone and Pinned draws the workspace's item; for Unpin, the list draws its row. Then it
// is a landing on the model (`landsOnModel`): the new row stays hidden under the card until it arrives
// (`holdDropped`), and a later reload retargets it (`followLanding`).
extension SidebarListViewComponents {
    /// How long a flight's card waits for its new place before it goes (a refused or undone pin).
    static let pinFlightWait: Duration = .milliseconds(400)
    /// How long a reload waits for the other half of a Pin or Unpin before it shows the half it has.
    static let pinHoldWait: Duration = .milliseconds(150)

    /// The start of every reload: notes the person's gesture (an animated reload the model did not cause), then
    /// returns false when this reload waits for the other half of a Pin or Unpin (`holdsHalfPin`), and otherwise
    /// starts the flight of one that this reload shows.
    func beginReload(animated: Bool, adopt: Bool, fromModel: Bool) -> Bool {
        if animated, !fromModel { model.noteUserIntent() }
        if holdsHalfPin(animated: animated, adopt: adopt) { return false }
        startPinFlight(animated: animated)
        return true
    }

    /// Before the rows apply: when this change pins or unpins one drawn workspace, puts a card of its row where the
    /// row is now and makes it the list's landing. The source row, under the card, goes at once (`isUnderCard`); an
    /// unpinned tile stays hidden under it (`heldViews`).
    private func startPinFlight(animated: Bool) {
        switch SidebarPinnedState.workspaceRenderMode(for: SidebarLayoutDocument.pinnedSectionID, usesDocument: model.docDrag != nil) {
        case .unifiedListRows:
            return
        case .blockItems:
            break
        }
        guard animated, drag == nil, settling == nil, landing == nil, model.docDrag != nil, let blocks,
              let window, Motion.sidebar.animatesMovement(in: window), Motion.canAnimate(in: self) else { return }
        let pinned = SidebarDocStore.pinnedSection
        // The workspaces Pinned draws now (the block as it is on screen) and those the new blocks put there.
        let drawn = drawnPins()
        let joining = Set(blocks.items(of: pinned).compactMap { blocks.infos[$0.id]?.workspace })
        // The App's pin state answers before the blocks do when the rows reload first: asked of rows that leave the list
        // and of the few workspaces Pinned draws. Without it (a list with no App), the blocks alone decide. A workspace
        // the App no longer has (closed) is neither: its tile leaves with no flight.
        let isPinned = model.workspacePin?.isPinned
        let pins = rowViews.compactMap { key, view -> (WorkspaceID, NSView)? in
            guard case let .workspace(id) = key, !view.isHidden, drawn[id] == nil,
                  joining.contains(id) || (model.workspace(id) == nil && isPinned?(id) == true) else { return nil }
            return (id, view)
        }
        let unpins = drawn.filter { id, _ in
            guard let isPinned else { return !joining.contains(id) }
            return isPinned(id) == false
        }
        let (id, source, pinning): (WorkspaceID, NSView, Bool)
        if pins.count == 1, unpins.isEmpty {
            (id, source, pinning) = (pins[0].0, pins[0].1, true)
        } else if unpins.count == 1, pins.isEmpty, let unpin = unpins.first {
            (id, source, pinning) = (unpin.key, unpin.value, false)
        } else {
            return
        }
        // As a tile drag cuts it: within the list, a row's pill, not the trim past the edge.
        let frame = convert(source.bounds, from: source).clippedX(to: bounds)
        guard frame.width > 0, frame.height > 0, frame.intersects(visibleRect) else { return }
        // The card is the row as it is on screen, with no material of its own: the picture draws the row's fill. It spans
        // the list's width and moves only up or down, so what stays put between the two rows (the ⋮ and the ✕ in one
        // column) stays put on the card; only the name and the pin move across it (`SidebarPinFlightPictures`).
        let pictures = SidebarPinFlightPictures(from: cardParts(of: source, cut: frame))
        let card = cardFrame(frame)
        let lift = DragLiftView(content: pictures, count: 1, surface: false)
        lift.frame = card
        addSubview(lift)
        lift.layoutSubtreeIfNeeded() // the landing springs from the card's laid-out shape, not from a zero size
        // `hiddenKeys`: the workspace's list row, as `dropped` finds a dropped row (Unpin lands on it).
        let flight = Drag(payload: .workspaces([id]), grabbedKey: .workspace(id), hiddenKeys: [.workspace(id)], grabOffsetY: 0,
                          gapHeight: metrics.rowHeight, lift: lift, target: nil)
        flight.pinFlight = SidebarPinFlight(workspace: id, pins: pinning, pictures: pictures)
        flight.flightStart = card
        if !pinning {
            // The tile stays drawn until the blocks reload: hidden under the card, shown again if it is still drawn when
            // the card goes (`finishLand`).
            source.alphaValue = 0
            flight.heldViews = [source]
        }
        landing = flight
        pinFlights.flightDeadline.schedule(after: Self.pinFlightWait) { @MainActor [weak self, weak flight] in
            guard let self, let flight, self.landing === flight, !flight.landsOnModel else { return }
            self.finishLand(flight, then: nil)
        }
    }

    /// The pinned workspaces the Pinned block draws now, with their tiles.
    private func drawnPins() -> [WorkspaceID: NSView] {
        let pinned = SidebarDocStore.pinnedSection
        var drawn: [WorkspaceID: NSView] = [:]
        // Every block of Pinned: a band cut into runs draws one per run (`SidebarBandRuns`).
        for case let block as SidebarBlockRowView in rowViews.values {
            guard case let .block(key) = block.key, SidebarBandRuns.section(ofKey: key) == pinned,
                  let content = block.region.content, let section = content.sections.first(where: { $0.id.rawValue == pinned }) else { continue }
            for item in section.items {
                if let workspace = content.infos[item.id]?.workspace, let view = block.region.itemView(item.id) { drawn[workspace] = view }
            }
        }
        return drawn
    }

    /// Whether this reload waits: the model reaches the list in two parts, the rows and the blocks, a layout pass
    /// apart and in either order. Shown one by one, a Pin or Unpin moved every row below the workspace twice, down and
    /// back up (the new list row opened while its tile still held its place in Pinned, then the tile closed). Shown
    /// together, each row moves once. The App's pin state says which half is missing. A missing half that does not
    /// come in `pinHoldWait` (a refused pin, or a pin state that disagrees for good) shows what there is, and that
    /// disagreement is not waited for again. A drop's reload (`adopt`) never waits.
    private func holdsHalfPin(animated: Bool, adopt: Bool) -> Bool {
        let hold = pinFlights
        switch SidebarPinnedState.workspaceRenderMode(for: SidebarLayoutDocument.pinnedSectionID, usesDocument: model.docDrag != nil) {
        case .unifiedListRows:
            hold.until = nil
            return false
        case .blockItems:
            break
        }
        guard animated, !adopt, drag == nil, settling == nil, landing == nil, let isPinned = model.workspacePin?.isPinned,
              model.docDrag != nil, let blocks else {
            hold.until = nil
            return false
        }
        let half = halfPins(isPinned, blocks)
        if half.isEmpty || half == hold.spent {
            if half.isEmpty { hold.spent = [] }
            hold.until = nil
            return false
        }
        let now = ContinuousClock.now
        if let until = hold.until {
            guard now >= until else { return true }
            (hold.until, hold.spent) = (nil, half)
            return false
        }
        hold.until = now + Self.pinHoldWait
        hold.holdDeadline.schedule(after: Self.pinHoldWait) { @MainActor [weak self] in
            guard let self, self.pinFlights.until != nil else { return }
            self.reload(animated: true, fromModel: true)
        }
        return true
    }

    /// The workspaces the rows and the blocks disagree on: a pinned one still listed or not yet in Pinned, an unpinned
    /// one still in Pinned or not yet listed. A workspace the App does not have (closed) is in neither half.
    private func halfPins(_ isPinned: (WorkspaceID) -> Bool?, _ blocks: SidebarListBlocks) -> Set<WorkspaceID> {
        let inPinned = Set(blocks.items(of: SidebarDocStore.pinnedSection).compactMap { blocks.infos[$0.id]?.workspace })
        // The tiles Pinned draws now: an unpinned one the new blocks dropped before its row is listed.
        let drawn = Set(drawnPins().keys)
        var shown = inPinned.union(drawn)
        for key in rowViews.keys { if case let .workspace(id) = key { shown.insert(id) } }
        return shown.filter { id in
            // A member pinned inside its group stays listed (its row moved in place, not to Pinned).
            guard let pins = isPinned(id), model.workspace(id)?.isPinnedInGroup != true else { return false }
            let (listed, pinned) = (model.workspace(id) != nil, inPinned.contains(id))
            return pins ? listed || !pinned : pinned ? listed : !listed && drawn.contains(id)
        }
    }

    /// After each reload: a waiting flight lands once its new place is drawn.
    func followPinFlight() {
        guard let flight = landing, let carried = flight.pinFlight, !flight.landsOnModel, flight.lift.superview === self else { return }
        let id = carried.workspace
        let listed = displayed.row(for: .workspace(id)) != nil
        if carried.pins {
            let pinned = SidebarDocStore.pinnedSection
            guard !listed, let blocks,
                  let item = blocks.items(of: pinned).first(where: { blocks.infos[$0.id]?.workspace == id }) else { return }
            flight.docItems = [item.id.rawValue]
        } else {
            guard listed else { return }
        }
        // The row as it lands, pictured before it hides under the card: the card turns into it as it starts to move, so
        // it lands on the same pixels (no pop) and leaves as the row it was (no jump at the start).
        let (views, _, frame) = dropped(flight)
        var arriving: SidebarPinCardParts?
        if let view = views.first, let frame {
            // Pinned under the pointer (the first list row goes up one slot into Pinned, under a still pointer): the
            // tile is pictured lit, as the pointer will light it, so the row's hover fill holds through the flight
            // (Lucas 2026-12-01: "keep the hover state of the workspace while the cursor is on it"). A list row takes
            // the list's hover in the apply before this.
            if let tile = view as? SidebarItemRowView { Motion.withoutAnimation { tile.pointerHover?.refresh() } }
            view.layoutSubtreeIfNeeded()
            // A row or tile made in this reload sets its inks in `updateLayer`, at the next display: pictured before
            // it, its name and pin drew in the default ink, white, until the card went (Lucas 2026-12-02: "the title
            // and the pin briefly turn white"). It is hidden under the card, so its colors apply at once, in each view:
            // a layer-backed view's display does not run its subviews' `updateLayer` (the name's own ink).
            Motion.withoutAnimation { Self.displayNow(view) }
            let cut = convert(view.convert(frame, from: self).intersection(view.bounds), from: view)
            arriving = cardParts(of: view, cut: cut)
        }
        flight.landsOnModel = true
        // The card turns into the new row in the landing's own transaction: a card that does not move (the row stays
        // under it) still lands only when its name, pin and crossfade end.
        land(flight, at: holdDropped(flight).map(cardFrame), alongside: arriving.map { parts in { carried.pictures.arrive(parts) } })
    }

    /// A flight card's frame for a row at `row` (list coordinates): the row's height and place, the list's width.
    private func cardFrame(_ row: NSRect) -> NSRect {
        NSRect(x: bounds.minX, y: row.minY, width: bounds.width, height: row.height)
    }

    /// The parts of `view` (a list row or a tile) a flight card draws, in the card's coordinates (`cardFrame` of
    /// `cut`, the row's part in the list): the row without its name and pin, the name, and the pin.
    private func cardParts(of view: NSView, cut: NSRect) -> SidebarPinCardParts {
        let card = cardFrame(cut)
        func inCard(_ rect: NSRect, of sub: NSView) -> NSRect {
            convert(rect, from: sub).offsetBy(dx: -card.minX, dy: -card.minY)
        }
        let pin = Self.pinGlyph(of: view)
        // A tile's name draws through its marquee label (`SidebarMarqueeTitle`) unless the look keeps its own label.
        let tile = view as? SidebarItemRowView
        let tileName: NSView? = tile.map { $0.titleMarquee.label.isHidden ? $0.title : $0.titleMarquee.label }
        let title: NSView? = (view as? WorkspaceRowView)?.title ?? tileName
        let name = title.flatMap { title -> SidebarPinCardParts.Part? in
            guard !title.isHiddenOrHasHiddenAncestor, title.bounds.width > 0 else { return nil }
            return Self.picture(of: title, frame: title.bounds).map { .init(image: $0, frame: inCard(title.bounds, of: title)) }
        }
        let rowCut = view.convert(cut, from: self)
        let rest = Self.picture(of: view, frame: rowCut, hiding: (pin?.views ?? []) + (name == nil ? [] : title.map { [$0] } ?? []))
        return SidebarPinCardParts(
            row: rest.map { .init(image: $0, frame: inCard(rowCut, of: view)) },
            name: name,
            pin: pin.map { glyph in
                SidebarPinGlyph(image: glyph.glyph.image, tint: glyph.glyph.tint, alpha: glyph.glyph.alpha, frame: inCard(glyph.glyph.frame, of: view))
            })
    }

    /// The pin of `view` (a list row or a tile) in its coordinates, and the views that draw it. A list row's is its
    /// hover Pin while it shows, else only the slot that Pin takes (an Unpin's pin goes there); a tile's is its leading
    /// pin, or the Unpin preview drawn in its place under the pointer (`SidebarPinToggle`).
    private static func pinGlyph(of view: NSView) -> (glyph: SidebarPinGlyph, views: [NSView])? {
        func inView(_ rect: NSRect, of sub: NSView) -> NSRect { view.convert(rect, from: sub.superview) }
        func centered(_ image: NSImage, in rect: NSRect) -> NSRect {
            NSRect(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2, width: image.size.width, height: image.size.height)
        }
        if let row = view as? WorkspaceRowView {
            if let button = row.pinSlot.made, !button.isHidden, button.alphaValue > 0.01, let image = button.image {
                let glyph = SidebarPinGlyph(image: image, tint: button.contentTintColor, alpha: button.alphaValue,
                                            frame: centered(image, in: inView(button.frame, of: button)))
                return (glyph, [button])
            }
            // The Pin's slot on hover: two slots in from the trailing column, past the ✕ and the ⋮ (`layoutPin`). Not
            // the slots' last frames: at rest the unread dot holds the column and the ✕ sits one slot in.
            let slot = SidebarStyle.trailingColumnFrame(rowWidth: row.bounds.width, centerY: row.bounds.midY, side: SidebarStyle.controlSize, slot: 2)
            return (SidebarPinGlyph(image: nil, tint: nil, alpha: 0, frame: slot), [])
        }
        guard let tile = view as? SidebarItemRowView, let mark = tile.pinSquareView as? NSImageView, !mark.isHidden,
              let image = mark.image else { return nil }
        let toggle = tile.pinToggle
        if let toggle, toggle.isPreviewing, let preview = toggle.button.image {
            let glyph = SidebarPinGlyph(image: preview, tint: toggle.button.contentTintColor, alpha: 1,
                                        frame: centered(preview, in: inView(toggle.button.frame, of: toggle.button)))
            return (glyph, [mark, toggle.button])
        }
        let glyph = SidebarPinGlyph(image: image, tint: mark.contentTintColor, alpha: toggle?.markRestAlpha ?? mark.alphaValue,
                                    frame: inView(mark.frame, of: mark))
        return (glyph, [mark] + (toggle.map { [$0.button] } ?? []))
    }

    /// Runs the pending display of `view` and of every view in it, parents first (a row sets its name's ink before the
    /// name applies it).
    private static func displayNow(_ view: NSView) {
        view.displayIfNeeded()
        for sub in view.subviews where !sub.isHidden { displayNow(sub) }
    }

    /// What `frame` of `view` shows now, without the views in `hiding`.
    private static func picture(of view: NSView, frame: NSRect, hiding: [NSView] = []) -> NSImage? {
        guard frame.width > 0, frame.height > 0, let rep = view.bitmapImageRepForCachingDisplay(in: frame) else { return nil }
        // Their layers too: a layer-drawn button (`wantsUpdateLayer`) is pictured from its layer, which a view hidden
        // this turn has not hidden yet (the struck pin still drew in the card).
        let shown = hiding.filter { !$0.isHidden }
        Motion.withoutAnimation {
            for hidden in shown {
                hidden.isHidden = true
                hidden.layer?.isHidden = true
            }
        }
        view.cacheDisplay(in: frame, to: rep)
        Motion.withoutAnimation {
            for hidden in shown {
                hidden.isHidden = false
                hidden.layer?.isHidden = false
            }
        }
        let image = NSImage(size: frame.size)
        image.addRepresentation(rep)
        return image
    }
}

/// A Pin or Unpin flight: the workspace its card carries, whether it goes into Pinned, and the card's pictures.
struct SidebarPinFlight {
    let workspace: WorkspaceID
    let pins: Bool
    let pictures: SidebarPinFlightPictures
}

/// A list's Pin and Unpin timing (`SidebarListView+PinFlight`): the reload that waits for a pin's other half, until
/// when, and the disagreement already waited for; and the deadlines of that wait and of a flight's card.
@MainActor
final class SidebarPinFlights {
    var until: ContinuousClock.Instant?
    var spent: Set<WorkspaceID> = []
    let holdDeadline = DemandTimer(owner: "SidebarPinFlights.hold")
    let flightDeadline = DemandTimer(owner: "SidebarPinFlights.flight")
}
