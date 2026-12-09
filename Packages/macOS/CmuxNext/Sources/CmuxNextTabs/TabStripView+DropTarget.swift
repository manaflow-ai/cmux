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

    @discardableResult
    public func dropEnded(committed: TabDropProposal?) -> (@MainActor (Bool) -> Void)? {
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
        case .tab(let id, _, _): commitPhantom(tabID: TabID(id))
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
