public import CmuxNextDesign
public import AppKit

// Adapts the strip's phantom-gap API to the shared drop-target protocol.
extension TabStripView: TabDropTargetProviding {
    public func dropHitTest(screenPoint: CGPoint, payload: TabDragPayload) -> TabDropProposal? {
        let target: TabStripDropTarget?
        switch payload {
        case .tab(_, _, let width):
            target = updatePhantom(atScreenPoint: screenPoint, width: width > 0 ? width : nil)
        case .tabGroup(_, _, _, let width):
            target = updateGroupPhantom(atScreenPoint: screenPoint, width: width)
        }
        groups.dropPayload = target == nil ? nil : payload
        guard let target else { return nil }
        return TabDropProposal(
            kind: .strip(stripID: target.stripID, index: target.index, groupID: target.groupID?.rawValue),
            highlightFrame: target.ghostFrame,
            ghostFrame: target.ghostFrame,
            ghostSpan: tabsScreenSpan
        )
    }

    /// The tabs area's horizontal span on screen: where an inline drag ghost may draw.
    var tabsScreenSpan: ClosedRange<CGFloat>? {
        guard let window else { return nil }
        let frame = window.convertToScreen(tabsClip.convert(tabsClip.bounds, to: nil))
        return frame.width > 0 ? frame.minX...frame.maxX : nil
    }

    /// A drag of the tab (or group) this strip handed off ended with no move while its gap stood at its own place
    /// (released there, or Escape): it shows in that gap, which the others already make room for, so nothing moves
    /// but the ghost settling into it. Closing the gap and opening the tab again played a close and an open for a
    /// drop that changed nothing (Leo 2026-12-09). False, changing nothing, when the gap is elsewhere or closed.
    func restoreIntoOwnGap(_ payload: TabDragPayload?) -> Bool {
        guard let payload, let index = dropPlaceholderIndex else { return false }
        let moving: Set<TabID>
        switch payload {
        case .tab(let id, _, _):
            guard detachedID == TabID(id) else { return false }
            moving = [TabID(id)]
        case .tabGroup(let id, _, _, _):
            guard groups.detachedGroupID == TabGroupID(id) else { return false }
            moving = Set(model.orderedTabs.filter { $0.groupID == TabGroupID(id) }.map(\.id))
        }
        // Its own place: as many shown tabs before the gap as before it in the model, in its own group.
        let shown = Set(displayed.map(\.id))
        let before = model.orderedTabs.prefix { !moving.contains($0.id) }.count(where: { shown.contains($0.id) })
        let group = model.orderedTabs.first { moving.contains($0.id) }?.groupID
        let sameGroup: Bool = if case .tab = payload { dropPlaceholderGroup == group } else { true }
        guard index == before, sameGroup else { return false }
        (phantomPoint, dropPlaceholderIndex, dropPlaceholderGroup, groups.phantomWidth, groups.phantomTabWidth) = (nil, nil, nil, nil, nil)
        if case .tab = payload { detachedID = nil } else { groups.detachedGroupID = nil }
        sync(fromModel: false, restoring: true)
        return true
    }

    /// Where `payload`'s tab (or group: its chip through its last member) rests in this strip, on screen: its slot as
    /// laid out now, not where a move shows it this frame. A drag the session cancels (Escape, no target, its own
    /// place) lands its ghost here, where the restored tab is, not where the tab was when it left the strip, a slot or
    /// more away mid-reorder (Leo 2026-12-09: "put it back to the end, an animation kinda plays erroneously").
    public func restingScreenFrame(of payload: TabDragPayload) -> CGRect? {
        guard let window else { return nil }
        let frame: CGRect?
        switch payload {
        case .tab(let id, _, _):
            frame = cells[TabID(id)]?.frame
        case .tabGroup(let id, _, _, _):
            let group = TabGroupID(id)
            frame = groups.chips[group].map { chip in
                let maxX = displayed.filter { $0.groupID == group }.compactMap { cells[$0.id]?.frame.maxX }.max() ?? chip.frame.maxX
                return CGRect(x: chip.frame.minX, y: chip.frame.minY, width: maxX - chip.frame.minX, height: chip.frame.height)
            }
        }
        guard let frame, frame.width > 0.5 else { return nil }
        return window.convertToScreen(tabsClip.convert(frame, to: nil))
    }

    public func dropExited() {
        groups.dropPayload = nil
        hidePhantom()
    }

    /// A drop committed here still waits for its tab: the strip does not list `id` yet (`pendingDrop`).
    public func awaitsDrop(of id: TabID) -> Bool { pendingDrop?.id == id }

    /// The tab of a drop committed here stands in the strip: its own cell took the drop's start.
    public func showsDropped(_ id: TabID) -> Bool { pendingDrop?.id != id && cells[id] != nil && !dying.contains(id) }

    @discardableResult
    public func dropEnded(committed: TabDropProposal?) -> (@MainActor (Bool) -> Void)? {
        dropEnded(committed: committed, card: nil)
    }

    /// `dropEnded(committed:)` for a tab whose drag card stands at `card` on screen at the release: the tab takes over
    /// from there (`commitPhantom(tabID:from:)`).
    @discardableResult
    public func dropEnded(committed: TabDropProposal?, card: CGRect?) -> (@MainActor (Bool) -> Void)? {
        let payload = groups.dropPayload
        groups.dropPayload = nil
        guard let committed, case .strip(let stripID, _, _) = committed.kind, stripID == model.stripID, let payload else {
            if !restoreIntoOwnGap(payload) { hidePhantom() }
            return nil
        }
        let commitID = UUID()
        dropCommitID = commitID
        // Snapshot both sides of the commit: rollback reverts only what this
        // drop changed and keeps an unrelated pending reorder or regroup.
        let before = (order: orderOverride, membership: groups.membershipOverride)
        switch payload {
        case .tab(let id, _, _):
            commitPhantom(tabID: TabID(id), from: card.flatMap { card in window.map { tabsClip.convert($0.convertFromScreen(card), from: nil) } })
        case .tabGroup(let id, _, _, _): commitGroupPhantom(groupID: TabGroupID(id))
        }
        let after = (order: orderOverride, membership: groups.membershipOverride)
        return { [weak self] landed in
            guard let self, dropCommitID == commitID else { return }
            dropCommitID = nil
            guard !landed else { return }
            pendingDrop = nil
            // A new drag can hover here while this move is still waiting.
            // Its gap belongs to its pointer, not to the failed commit.
            if phantomPoint == nil {
                dropPlaceholderIndex = nil
                dropPlaceholderGroup = nil
                groups.phantomWidth = nil
                groups.phantomTabWidth = nil
            }
            if after.order != before.order, orderOverride == after.order { orderOverride = before.order }
            if after.membership != before.membership, groups.membershipOverride == after.membership {
                groups.membershipOverride = before.membership
            }
            sync(fromModel: false)
        }
    }
}
