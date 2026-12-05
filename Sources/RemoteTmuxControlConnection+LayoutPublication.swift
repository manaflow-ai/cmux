import CmuxRemoteSession
import Foundation

extension RemoteTmuxControlConnection {
    /// Drops tmux `#[...]` style tokens from an expanded format (tmux marks
    /// the active pane by reversing its index; the dot carries that signal
    /// here).
    static func strippingStyleTokens(_ value: String) -> String {
        value.replacingOccurrences(
            of: "#\\[[^\\]]*\\]", with: "", options: .regularExpression
        )
    }

    /// Applies tmux's authoritative window name to every topology phase that
    /// can later publish the window. Returns whether already-published state changed.
    @discardableResult
    func applyWindowName(windowId: Int, name: String) -> Bool {
        var publishedChanged = false
        if let window = windowsByID[windowId], window.name != name {
            windowsByID[windowId] = window.replacingName(with: name)
            publishedChanged = true
        }
        if var pending = pendingLayouts[windowId], pending.name != name {
            pending.name = name
            pendingLayouts[windowId] = pending
        }
        if let staged = initialBatchStaged[windowId], staged.name != name {
            initialBatchStaged[windowId] = staged.replacingName(with: name)
        }
        return publishedChanged
    }


    /// Window ids from a topology population that started with NO published
    /// windows (first attach, reconnect reseed into an empty table), still
    /// awaiting their rects reply. While non-nil, verified windows accumulate
    /// in `initialBatchStaged` and flush to `windowsByID` in ONE atomic
    /// publish when the set drains. Without the barrier, each window would
    /// publish in rects-reply arrival order, and the mirror layer's tab
    /// creation order — and with it which tab ends up selected and which
    /// mirrors take their one-time size claim from a hidden, collapsed
    /// container — would be a race between round trips.
    func applyLayout(
        windowId: Int, layout: String, visibleLayout: String? = nil, zoomed: Bool = false
    ) {
        guard let node = RemoteTmuxRawLayoutParser.parse(layout) else { return }
        // The layout's root carries the window's actual size — the parity
        // edge for claims the sent ledger believes were delivered.
        reassertWindowClaimIfLayoutDisagrees(
            windowId: windowId, layoutColumns: node.width, layoutRows: node.height
        )
        // Preserve any name tmux already reported (a %layout-change carries no name).
        let existingName = windowsByID[windowId]?.name
            ?? pendingLayouts[windowId]?.name
            ?? initialBatchStaged[windowId]?.name
            ?? ""
        let visibleNode = visibleLayout.flatMap { RemoteTmuxRawLayoutParser.parse($0) }
        let raw = RemoteTmuxRawWindowLayout(
            node: node, visibleNode: visibleNode, zoomed: zoomed && visibleNode != nil
        )
        // tmux reports `%layout-change` for every window of the session when one window's size
        // is set, and most of those layouts did not change. Fetching rects for each of them is
        // a full round of `list-panes` per tab switch on a host with hundreds of windows.
        guard !layoutIsAlreadyCurrent(windowId: windowId, raw: raw) else {
            ensureBorderStatusSubscription(windowId: windowId)
            #if DEBUG
            cmuxDebugLog("remote.rects.skip @\(windowId) layout unchanged")
            #endif
            return
        }
        stagePendingLayout(
            windowId: windowId,
            node: node, visibleNode: visibleNode,
            zoomed: raw.zoomed,
            name: existingName
        )
    }

    /// Whether staging `raw` for `windowId` would only repeat a rects fetch whose answer cmux
    /// already has or is waiting for. That holds when the newest layout cmux knows for the window
    /// is `raw`: the pending layout while its fetch is in flight, otherwise the layout behind the
    /// published (or initial-batch) tree. A window owed a refetch never counts as current.
    ///
    /// Skipping keeps the quarantine intact: nothing publishes here, and the tree observers see
    /// is still the one a rects reply verified for this same layout.
    func layoutIsAlreadyCurrent(windowId: Int, raw: RemoteTmuxRawWindowLayout) -> Bool {
        guard !windowsOwingRectsRefetch.contains(windowId) else { return false }
        if let pending = pendingLayouts[windowId] {
            return pending.inFlight && pending.raw == raw
        }
        guard windowsByID[windowId] != nil || initialBatchStaged[windowId] != nil else {
            return false
        }
        return verifiedRawLayouts[windowId] == raw
    }


    /// Quarantines a parsed layout and drives the rects fetch that will
    /// publish it. Coalesces: while a fetch is in flight, newer layouts just
    /// replace the pending tree (bumping the generation) and mark it dirty
    /// for ONE follow-up fetch.
    func stagePendingLayout(
        windowId: Int,
        node: RemoteTmuxLayoutNode,
        visibleNode: RemoteTmuxLayoutNode?,
        zoomed: Bool,
        name: String
    ) {
        // Every window passes through here at least once per control stream (attach,
        // %window-add, a reconnect's restage), so this covers watching
        // `pane-border-status`, the only layout input tmux changes without announcing
        // it (see borderStatusSubscriptionPrefix). A restage skipped because the layout
        // is current calls the same helper.
        ensureBorderStatusSubscription(windowId: windowId)
        // This fetch is the refetch the window was owed.
        windowsOwingRectsRefetch.remove(windowId)
        var pending = pendingLayouts[windowId] ?? RemoteTmuxPendingLayout(
            node: node, visibleNode: visibleNode, zoomed: zoomed, name: name, generation: 0
        )
        pending.node = node
        pending.visibleNode = visibleNode
        pending.zoomed = zoomed
        pending.name = name
        pending.generation += 1
        pending.retriesRemaining = 1
        if pending.inFlight {
            pending.dirty = true
            pendingLayouts[windowId] = pending
            return
        }
        pending.inFlight = requestPaneRects(windowId: windowId, generation: pending.generation)
        // Send failure leaves inFlight false. Backpressure already began
        // reconnecting; the not-connected/no-writer case is recovered the
        // same way — the next (re)connect's spawn resets this table and the
        // attach list-windows restages every window. The raw tree stays
        // quarantined either way.
        pendingLayouts[windowId] = pending
        #if DEBUG
        cmuxDebugLog("remote.rects.stage @\(windowId) gen=\(pending.generation) sent=\(pending.inFlight ? 1 : 0)")
        #endif
    }


    /// Watches `windowId`'s `pane-border-status` once per control stream.
    func ensureBorderStatusSubscription(windowId: Int) {
        guard !borderStatusSubscribedWindows.contains(windowId) else { return }
        borderStatusSubscribedWindows.insert(windowId)
        subscribeWindowBorderStatus(windowId: windowId)
    }


    /// Whether a layout for `windowId` is still quarantined behind its rects
    /// fetch. A divider send's barrier ack consults this to tell "no layout
    /// event followed the resize" (judge now) from "the resize's layout is in
    /// flight to publication" (the publication's reconcile judges).
    func hasPendingLayout(windowId: Int) -> Bool {
        pendingLayouts[windowId] != nil
    }

    /// Marks `windowId` resolved (published into staging, dropped, or closed)
    /// for the initial atomic batch; flushes the batch when it drains.
    func finishInitialBatchMember(_ windowId: Int) {
        guard var awaiting = initialBatchAwaiting else { return }
        awaiting.remove(windowId)
        initialBatchAwaiting = awaiting
        flushInitialBatchIfDrained()
    }


    func flushInitialBatchIfDrained() {
        guard let awaiting = initialBatchAwaiting, awaiting.isEmpty else { return }
        for (id, window) in initialBatchStaged { windowsByID[id] = window }
        rebuildPublishedPaneOwnership()
        initialBatchStaged = [:]
        initialBatchAwaiting = nil
        prunePaneState(keeping: paneIDsForStatePruning())
        record("initial-batch-published")
        // Readiness is claimed here and nowhere earlier: this is the first point at which the
        // connection holds windows a mirror can actually show. `%enter` and `%window-add` do not
        // qualify — the former only means control mode was reached, the latter only requests a
        // list. An empty batch is not readiness either, so a stream that reaches this point with
        // nothing published stays pending until it ends.
        if !windowsByID.isEmpty {
            resolveInitialTopology(ready: true)
        }
        #if DEBUG
        cmuxDebugLog("remote.rects.batchFlush windows=\(windowsByID.keys.sorted())")
        #endif
        observers.notifyTopologyChanged()
        scheduleAttachRedrawKickIfNeeded()
    }


    /// THE publication point for layout geometry — the module invariant:
    /// `windowsByID` (what observers read) only ever holds trees whose leaf
    /// rects came from list-panes. Quarantined layouts (`pendingLayouts`)
    /// are published here, generation-guarded, or not at all.
    func handlePaneRectsReply(windowId: Int, generation: Int, lines: [String]) {
        #if DEBUG
        cmuxDebugLog(
            "remote.rects.reply @\(windowId) gen=\(generation) pendingGen=\(pendingLayouts[windowId]?.generation ?? -1) "
                + "lines=\(lines.count) awaiting=\(initialBatchAwaiting.map(String.init(describing:)) ?? "nil")"
        )
        #endif
        let snapshotKey = RemoteTmuxPaneTitleSnapshotKey(windowId: windowId, generation: generation)
        let snapshotRevision = paneTitleMetadataSnapshotRevisions.removeValue(forKey: snapshotKey) ?? 0
        guard var pending = pendingLayouts[windowId] else {
            // Window closed while the fetch was in flight; nothing to publish.
            return
        }
        pending.inFlight = false
        // A generation-stale reply is not discarded outright. Under continuous
        // churn every reply is one generation behind by the time it lands
        // (%layout-change inter-arrival < one round trip), so discard-and-
        // refetch never converges: `windowsByID` freezes at the pre-churn tree
        // while claims and tmux keep agreeing (seed-1 fuzz iter 10 starved
        // publication for 32 s this way). Instead, verify the reply against
        // the CURRENT tree: if it covers every required pane it publishes
        // below — true as of that reply — and the one follow-up fetch it owes
        // reconciles exactness within a round trip.
        let isStaleReply = generation != pending.generation
        var rects: [Int: (x: Int, y: Int, width: Int, height: Int)] = [:]
        var labels: [Int: String] = [:]
        var titleMetadata: [Int: RemoteTmuxPaneTitleMetadata] = [:]
        var panesWithoutTitleMetadata: Set<Int> = []
        var activePane: Int?
        var titleRowPlacement: RemoteTmuxPaneTitleRowPlacement?
        for line in lines {
            // "%id left top width height active border-status :format…" —
            // the expanded pane-border-format is the first part of the final
            // field (it may contain spaces) behind the ':' sentinel; a unit
            // separator then carries pane-title metadata.
            let parts = line.split(separator: " ", maxSplits: 7, omittingEmptySubsequences: false)
            guard parts.count >= 8,
                  let paneId = RemoteTmuxControlStreamParser.id(parts[0], sigil: "%"),
                  let x = Int(parts[1]), let y = Int(parts[2]),
                  let width = Int(parts[3]), let height = Int(parts[4]),
                  width > 0, height > 0
            else { continue }
            rects[paneId] = (x: x, y: y, width: width, height: height)
            if parts[5] == "1" { activePane = paneId }
            // `pane-border-status` is one window-level option, but only panes
            // touching the configured edge carry it in their border-status
            // field; interior panes report empty. Take the first non-empty
            // value so a trailing interior pane can't clear a real `top`/`bottom`
            // — otherwise the window-level placement flips reply to reply and the
            // title-row claim oscillates by a row and never settles.
            if let placement = RemoteTmuxPaneTitleRowPlacement(rawValue: String(parts[6])) {
                titleRowPlacement = placement
            }
            let expandedFields = String(parts[7].dropFirst()).split(
                separator: RemoteTmuxPaneTitleMetadata.fieldSeparator,
                maxSplits: 1,
                omittingEmptySubsequences: false
            )
            labels[paneId] = Self.strippingStyleTokens(String(expandedFields[0]))
            if expandedFields.count == 2,
               let metadata = RemoteTmuxPaneTitleMetadata(wireValue: String(expandedFields[1])) {
                titleMetadata[paneId] = metadata
            } else {
                panesWithoutTitleMetadata.insert(paneId)
            }
        }
        // The reply must cover EVERY pane of the tree it will publish:
        // `patchingLeafRects` leaves unknown leaves untouched, so a partial
        // reply (malformed line, zero-sized mid-resize rect, pane closed
        // between the layout event and this fetch) would smuggle raw
        // layout-string geometry into `windowsByID` — the exact thing the
        // quarantine exists to prevent.
        let requiredPanes = Set(pending.node.paneIDsInOrder)
            .union(pending.visibleNode.map { Set($0.paneIDsInOrder) } ?? [])
        guard !rects.isEmpty, requiredPanes.allSatisfy({ rects[$0] != nil }) else {
            if isStaleReply {
                // The structure changed mid-flight: this old snapshot cannot
                // cover the current tree, so nothing publishes. The owed
                // fetch returns the new structure's rects; the garbled-reply
                // retry budget is not burned on a reply that was never
                // expected to match.
                pending.inFlight = requestPaneRects(windowId: windowId, generation: pending.generation)
                pending.dirty = false
                pendingLayouts[windowId] = pending
                return
            }
            // Garbled/partial reply. Retry once; then drop the pending layout —
            // observers keep the last VERIFIED tree rather than ever seeing a
            // raw one.
            if pending.retriesRemaining > 0 {
                pending.retriesRemaining -= 1
                pending.inFlight = requestPaneRects(windowId: windowId, generation: pending.generation)
                pendingLayouts[windowId] = pending
            } else {
                dropPendingLayout(windowId: windowId)
            }
            return
        }
        for (paneId, metadata) in titleMetadata
        where (paneTitleMetadataLiveRevisionByPane[paneId] ?? 0) <= snapshotRevision {
            paneTitleMetadataByPane[paneId] = metadata
        }
        for paneId in panesWithoutTitleMetadata
        where (paneTitleMetadataLiveRevisionByPane[paneId] ?? 0) <= snapshotRevision {
            paneTitleMetadataByPane[paneId] = nil
        }
        for (paneId, label) in labels where paneHeaderLabels[paneId] != label {
            paneHeaderLabels[paneId] = label
        }
        if windowTitleRowPlacements[windowId] != titleRowPlacement {
            windowTitleRowPlacements[windowId] = titleRowPlacement
        }
        // The fetch's #{pane_active} is a fresh server snapshot: adopt it
        // whenever it differs, not only on first sight — an active-pane
        // change during a disconnect has no %window-pane-changed to replay,
        // so this is the path that repairs it. A user switch racing this
        // reply self-corrects: its own %window-pane-changed follows.
        if let activePane, activePaneByWindow[windowId] != activePane {
            activePaneByWindow[windowId] = activePane
            observers.emitActivePaneChanged(windowId, activePane)
        }
        let published = RemoteTmuxWindow(
            id: windowId,
            name: pending.name,
            width: pending.node.width,
            height: pending.node.height,
            layout: pending.node.patchingLeafRects(rects),
            visibleLayout: pending.visibleNode?.patchingLeafRects(rects),
            zoomed: pending.zoomed
        )
        // A reply to this generation verifies the pending tree, so its raw layout is what a later
        // window list or `%layout-change` compares against. A stale reply's rects belong to an
        // older layout: what it publishes is provisional, so it clears the record and the
        // follow-up fetch below records it once it succeeds.
        verifiedRawLayouts[windowId] = isStaleReply ? nil : pending.raw
        if pending.dirty || isStaleReply {
            // A newer layout superseded this one mid-flight: publish this
            // verified state now (it is true as of this reply) and fetch the
            // newer generation once.
            pending.dirty = false
            pending.inFlight = requestPaneRects(windowId: windowId, generation: pending.generation)
            pendingLayouts[windowId] = pending
        } else {
            pendingLayouts[windowId] = nil
        }
        record("pane-rects @\(windowId)")
        if initialBatchAwaiting != nil {
            // First population: hold verified windows in staging and publish
            // them all at once when the last reply lands, so observers never
            // see a partial topology and tab creation stays deterministic.
            initialBatchStaged[windowId] = published
            finishInitialBatchMember(windowId)
            return
        }
        let previous = windowsByID.updateValue(published, forKey: windowId)
        recordPublishedPaneOwnership(
            windowId: windowId,
            paneIds: published.paneIDsInOrder
        )
        if !windowOrder.contains(windowId) { windowOrder.append(windowId) }
        prunePaneState(keeping: paneIDsForStatePruning())
        observers.notifyTopologyChanged()
        // Publish first so every mirror surface adopts the verified grid before
        // capture-pane repaints what that grid newly exposed or rewrapped.
        repaintPanesTmuxRedrew(from: previous, to: published)
        // First-connect coverage for the attach redraw kick: if the grid was
        // computed before `.enter`, no post-connect `setClientSize` may ever
        // fire (layout settled + same-size dedupe upstream), so the
        // debounced-send consumer never runs. This publication is the earliest
        // point with populated topology; the geometry it holds predates tmux
        // processing the post-attach size apply, so the at-target check sees
        // the true pre-apply size. One-shot guarded — no-op when already
        // consumed (or when reseedAfterReconnect ran it).
        scheduleAttachRedrawKickIfNeeded()
    }

    func recordPublishedPaneOwnership(windowId: Int, paneIds: [Int]) {
        let livePaneIds = Set(paneIds)
        publishedWindowIdByPane = publishedWindowIdByPane.filter {
            $0.value != windowId || livePaneIds.contains($0.key)
        }
        for paneId in paneIds { publishedWindowIdByPane[paneId] = windowId }
    }

    func removePublishedPaneOwnership(windowId: Int) {
        publishedWindowIdByPane = publishedWindowIdByPane.filter { $0.value != windowId }
    }

    func prunePublishedPaneOwnership(liveWindowIds: Set<Int>) {
        publishedWindowIdByPane = publishedWindowIdByPane.filter {
            liveWindowIds.contains($0.value)
        }
    }

    func rebuildPublishedPaneOwnership() {
        publishedWindowIdByPane.removeAll(keepingCapacity: true)
        for windowId in windowOrder {
            guard let window = windowsByID[windowId] else { continue }
            for paneId in window.paneIDsInOrder { publishedWindowIdByPane[paneId] = windowId }
        }
    }


    /// Retry-or-drop for a rects fetch that errored: the pending layout must
    /// never be published raw, and must not dangle in-flight forever.
    func handlePaneRectsFailure(windowId: Int, generation: Int) {
        #if DEBUG
        cmuxDebugLog("remote.rects.error @\(windowId) gen=\(generation)")
        #endif
        let snapshotKey = RemoteTmuxPaneTitleSnapshotKey(windowId: windowId, generation: generation)
        paneTitleMetadataSnapshotRevisions[snapshotKey] = nil
        guard var pending = pendingLayouts[windowId] else { return }
        pending.inFlight = false
        if pending.generation != generation || pending.dirty {
            // A newer layout is owed a fetch regardless of this failure.
            pending.dirty = false
            pending.inFlight = requestPaneRects(windowId: windowId, generation: pending.generation)
            pendingLayouts[windowId] = pending
            return
        }
        if pending.retriesRemaining > 0 {
            pending.retriesRemaining -= 1
            pending.inFlight = requestPaneRects(windowId: windowId, generation: pending.generation)
            pendingLayouts[windowId] = pending
        } else {
            dropPendingLayout(windowId: windowId)
        }
    }


    /// Gives up on `windowId`'s pending layout after its fetch and retry both failed. Observers
    /// keep the last verified tree.
    func dropPendingLayout(windowId: Int) {
        pendingLayouts[windowId] = nil
        // The kept tree may be stale in a way its layout string does not show: the failed fetch
        // was perhaps the refresh for a `pane-border-status` change, or the tree was published
        // from an older layout's rects. Forget its raw layout so the next window list or
        // `%layout-change` for this window fetches rects again instead of finding it current.
        verifiedRawLayouts[windowId] = nil
        record("pane-rects-dropped @\(windowId)")
        finishInitialBatchMember(windowId)
        // The drop RESOLVES the pending layout. A mirror deferring a divider-hold verdict to
        // "this window's pending layout resolved" needs the resolution edge even when nothing
        // published, so notify and its reconcile judges against the kept tree.
        observers.notifyTopologyChanged()
    }


    /// Returns every pane that can still be published by an in-flight topology
    /// phase. A pane may be absent from the verified windows briefly while its
    /// layout, initial batch entry, or close-gap snapshot is being resolved.
    /// Pruning against only `windowsByID` would drop its metadata in that gap.
    func paneIDsForStatePruning() -> Set<Int> {
        var paneIDs = Set(windowsByID.values.flatMap { $0.paneIDsInOrder })
        for pending in pendingLayouts.values {
            paneIDs.formUnion(pending.node.paneIDsInOrder)
            if let visibleNode = pending.visibleNode {
                paneIDs.formUnion(visibleNode.paneIDsInOrder)
            }
        }
        paneIDs.formUnion(initialBatchStaged.values.flatMap { $0.paneIDsInOrder })
        paneIDs.formUnion(paneIDsRetainedUntilWindowList)
        return paneIDs
    }

    func prunePaneState(keeping paneIDs: Set<Int>) {
        discardPendingPaneSeeds(keeping: paneIDs)
        paneHeaderLabels = paneHeaderLabels.filter { paneIDs.contains($0.key) }
        paneTitleMetadataByPane = paneTitleMetadataByPane.filter { paneIDs.contains($0.key) }
        paneTitleMetadataLiveRevisionByPane = paneTitleMetadataLiveRevisionByPane.filter {
            paneIDs.contains($0.key)
        }
        paneOutputByteCounts = paneOutputByteCounts.filter { paneIDs.contains($0.key) }
        paneForegroundStates = paneForegroundStates.filter { paneIDs.contains($0.key) }
        paneAgentStatuses = paneAgentStatuses.filter { paneIDs.contains($0.key) }
        paneColors = paneColors.filter { paneIDs.contains($0.key) }
        sentPaneColors = sentPaneColors.filter { paneIDs.contains($0.key) }
    }
}
