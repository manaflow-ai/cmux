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
            hidePhantom()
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
