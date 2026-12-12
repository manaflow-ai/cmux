import CoreGraphics

extension TabStripView {
    /// Scrolls a newly added background tab into view on the open tween (keeping the selected tab visible beside it
    /// when it was already in view) so opening a background tab at the trailing edge ("at the caboose", Leo 2026-12-12)
    /// visibly shifts existing tabs left and animates the new tab into place instead of growing off-screen.
    func revealAddedBackgroundTabIfNeeded(
        added: Set<TabID>,
        previousResult: TabLayoutResult,
        mappingBefore: TabScrollMapping
    ) {
        guard hasSynced, drag == nil, pendingDrop == nil, !added.isEmpty,
              let candidate = backgroundRevealTarget(added: added, previousResult: previousResult, mappingBefore: mappingBefore) else { return }
        scrollOffset = TabScrollMath.offsetRevealingBackground(
            candidate.slot,
            keeping: candidate.anchor,
            current: scrollOffset,
            contentWidth: result.contentWidth,
            viewportWidth: viewportWidth,
            margin: metrics.scrollFadeWidth,
            leadingMargin: edgeFade.leadingMargin,
            fixedLeading: scrollMapping.band
        )
    }

    private func backgroundRevealTarget(
        added: Set<TabID>,
        previousResult: TabLayoutResult,
        mappingBefore: TabScrollMapping
    ) -> (slot: TabLayoutSlot, anchor: TabLayoutSlot?)? {
        guard let candidateIndex = result.slots.lastIndex(where: {
            added.contains($0.id) && !$0.isGroupChip && !$0.isCollapsed && $0.id != Self.placeholderID
        }) else { return nil }
        let candidate = result.slots[candidateIndex]
        if candidate.isPinned, scrollMapping.band > 0 { return nil }
        let oldMaxScroll = TabScrollMath.maxOffset(contentWidth: previousResult.contentWidth, viewportWidth: viewportWidth)
        let wasAtTrailingEnd = mappingBefore.offset >= oldMaxScroll - 1.0
        let selectedSlot = model.selectedID.flatMap { result.slot($0) }
        let selectedIndex = model.selectedID.flatMap { id in result.slots.firstIndex { $0.id == id } }
        let selectedWasVisible: Bool = {
            guard let id = model.selectedID, let oldSlot = previousResult.slot(id) else { return false }
            let viewMin = mappingBefore.viewX(oldSlot.x, isPinned: oldSlot.isPinned)
            let viewMax = mappingBefore.viewX(oldSlot.maxX, isPinned: oldSlot.isPinned)
            return viewMax > mappingBefore.band + 0.5 && viewMin < viewportWidth - 0.5
        }()
        let adjacentToSelected = selectedWasVisible && selectedIndex.map { abs(candidateIndex - $0) == 1 } == true
        let trailingPastEdge = candidate.maxX > scrollOffset + viewportWidth - 0.5
        let insertedAtVisibleEdge = candidate.x >= scrollOffset + mappingBefore.band - 0.5
            && candidate.x <= scrollOffset + viewportWidth + 0.5
            && trailingPastEdge
        guard adjacentToSelected || (wasAtTrailingEnd && trailingPastEdge) || insertedAtVisibleEdge else { return nil }
        return (candidate, selectedWasVisible ? selectedSlot : nil)
    }
}
