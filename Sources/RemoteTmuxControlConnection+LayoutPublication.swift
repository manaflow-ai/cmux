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
        let rawKey = RemoteTmuxRawLayoutKey(
            layout: layout, visibleLayout: visibleLayout ?? "", zoomed: zoomed && visibleNode != nil
        )
        // tmux announces every window of the session after any `refresh-client -C`, even a
        // size claim for one other window, and most of those announcements repeat the
        // layout this window already has. The published (or pending) tree came from this
        // exact layout, so there is nothing new to verify.
        let hasTree = pendingLayouts[windowId] != nil || windowsByID[windowId] != nil
            || initialBatchStaged[windowId] != nil
        if rectsQueries.isRepeat(rawKey, windowId: windowId, hasTree: hasTree) { return }
        stagePendingLayout(
            windowId: windowId,
            node: node, visibleNode: visibleNode,
            zoomed: rawKey.zoomed,
            name: existingName,
            rawKey: rawKey
        )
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
        name: String,
        rawKey: RemoteTmuxRawLayoutKey? = nil
    ) {
        // Every window that ever has a layout passes through here, so this is the
        // one place that covers attach, %window-add, and a reconnect's restage:
        // watch `pane-border-status`, the only layout input tmux changes without
        // announcing it (see borderStatusSubscriptionPrefix).
        if !borderStatusSubscribedWindows.contains(windowId) {
            borderStatusSubscribedWindows.insert(windowId)
            subscribeWindowBorderStatus(windowId: windowId)
        }
        var pending = pendingLayouts[windowId] ?? RemoteTmuxPendingLayout(
            node: node, visibleNode: visibleNode, zoomed: zoomed, name: name, generation: 0
        )
        pending.node = node
        pending.visibleNode = visibleNode
        pending.zoomed = zoomed
        pending.name = name
        pending.generation += 1
        pending.retriesRemaining = 1
        let owesQuery = rectsQueries.stage(
            windowId: windowId, layout: rawKey, windowQueryInFlight: pending.inFlight
        )
        if !owesQuery {
            // A rects reply that is still on its way already covers this layout. tmux
            // writes a command's reply after every notification it emitted before running
            // the command, and a notification describes the window as it was when it was
            // written, so a reply that follows this %layout-change in the stream reflects
            // this layout or something newer. Asking again would fetch the same rects.
            if pending.inFlight { pending.dirty = true }
            pendingLayouts[windowId] = pending
            return
        }
        pendingLayouts[windowId] = pending
        // The fetch goes out when the current read of the stream ends, together with
        // every other window that read staged (see ``flushOwedPaneRects(afterStreamRead:)``).
        if !isIngestingStream { flushOwedPaneRects(afterStreamRead: false) }
    }

    /// Asks for the rects of every window staged since the last flush: one
    /// `list-panes -s` for many windows, one `list-panes -t` each for a few.
    ///
    /// A client resize makes tmux re-lay out every window of the session and announce
    /// each one, and the announcements reach cmux spread over many reads of the stream.
    /// One session query answers all of them: its reply covers every window staged before
    /// it arrives, including those staged after it was sent. Each reply also republishes
    /// its windows and rebuilds the mirrors, so a query per window costs a round trip and
    /// a rebuild per window.
    ///
    /// While earlier rects queries are out, newly staged windows wait for their replies
    /// and then go out together: when a resize changes only some windows (the rest hold
    /// their own size claims), each read carries a few changed windows, and asking for
    /// them read by read would cost a query and a rebuild each.
    ///
    /// Outside a read of the stream (a caller staging a layout directly) there is no
    /// read end to wait for, so `afterStreamRead` is false and the windows go out now.
    func flushOwedPaneRects(afterStreamRead: Bool = true) {
        let request = rectsQueries.planOwedQueries(afterStreamRead: afterStreamRead) {
            self.pendingLayouts[$0].map { !$0.inFlight } ?? false
        }
        switch request {
        case nil:
            return
        case let .session(windows):
            // A send failure leaves every window quarantined; the reconnect it implies
            // restages them all.
            requestSessionPaneRects(stagedWindows: windows.count)
        case let .windows(windows):
            requestPaneRects(forWindows: windows)
        }
    }

    /// Sends one `list-panes -t` for each window, in order.
    private func requestPaneRects(forWindows windows: [Int]) {
        for windowId in windows {
            guard var pending = pendingLayouts[windowId] else { continue }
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
    }

    /// Publishes every window staged before a `list-panes -s` reply arrived, with one
    /// topology notification for all of them.
    func handleSessionPaneRectsReply(titleRevision: UInt64, lines: [String]) {
        rectsQueries.recordSessionQueryResolved()
        var linesByWindow: [Int: [String]] = [:]
        for line in lines {
            guard let space = line.firstIndex(of: " "),
                  let windowId = RemoteTmuxControlStreamParser.id(line[..<space], sigil: "@")
            else { continue }
            linesByWindow[windowId, default: []].append(String(line[line.index(after: space)...]))
        }
        #if DEBUG
        cmuxDebugLog(
            "remote.rects.reply.session windows=\(linesByWindow.count) pending=\(pendingLayouts.count) lines=\(lines.count)"
        )
        #endif
        var batch = RemoteTmuxRectsPublicationBatch()
        for windowId in pendingLayouts.keys.sorted() {
            guard var pending = pendingLayouts[windowId] else { continue }
            let windowLines = linesByWindow[windowId]
            let step = rectsQueries.sessionReplyStep(
                windowId: windowId, inReply: windowLines != nil, windowQueryInFlight: pending.inFlight
            )
            guard step == .publish, let windowLines else {
                // Not in the session's reply (it closed or left the session in the
                // meantime): ask for it on its own, which retries once and then drops.
                if step == .askAlone {
                    pending.inFlight = requestPaneRects(windowId: windowId, generation: pending.generation)
                    pendingLayouts[windowId] = pending
                }
                continue
            }
            applyPaneRectsReply(
                windowId: windowId,
                generation: pending.generation,
                lines: windowLines,
                titleRevision: titleRevision,
                into: &batch
            )
        }
        finishPaneRectsPublication(batch)
    }

    /// A failed session query falls back to one query per staged window, each with its
    /// own retry budget.
    func handleSessionPaneRectsFailure() {
        rectsQueries.recordSessionQueryResolved()
        for windowId in pendingLayouts.keys.sorted() {
            guard var pending = pendingLayouts[windowId],
                  rectsQueries.sessionReplyStep(
                      windowId: windowId, inReply: false, windowQueryInFlight: pending.inFlight
                  ) == .askAlone
            else { continue }
            pending.inFlight = requestPaneRects(windowId: windowId, generation: pending.generation)
            pendingLayouts[windowId] = pending
        }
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
        var batch = RemoteTmuxRectsPublicationBatch()
        applyPaneRectsReply(
            windowId: windowId,
            generation: generation,
            lines: lines,
            titleRevision: snapshotRevision,
            into: &batch
        )
        finishPaneRectsPublication(batch)
    }

    /// Verifies one window's rects reply against its pending tree and publishes it into
    /// `windowsByID`, leaving the topology notification and the follow-up repaints to
    /// ``finishPaneRectsPublication(_:)`` so a session reply notifies once for all of
    /// its windows.
    func applyPaneRectsReply(
        windowId: Int,
        generation: Int,
        lines: [String],
        titleRevision snapshotRevision: UInt64,
        into batch: inout RemoteTmuxRectsPublicationBatch
    ) {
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
                pendingLayouts[windowId] = nil
                // The published tree did not come from this layout.
                rectsQueries.forgetLayout(windowId: windowId)
                record("pane-rects-dropped @\(windowId)")
                finishInitialBatchMember(windowId)
                // The drop RESOLVES the pending layout (observers keep the
                // last verified tree). A mirror deferring a divider-hold
                // verdict to "this window's pending layout resolved" needs
                // the resolution edge even when nothing published — notify
                // so its reconcile runs and judges against the kept tree.
                batch.resolvedWithoutPublishing = true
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
        // A layout that arrived while this fetch was in flight is covered by it: the
        // reply came after that %layout-change in the stream, so it already reflects
        // that layout or a newer one, and a second fetch would return the same rects.
        // Anything newer than this reply announces itself with a %layout-change of its
        // own, which stages a fetch.
        pendingLayouts[windowId] = nil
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
        batch.published.append(RemoteTmuxRectsPublicationBatch.Entry(previous: previous, window: published))
    }

    /// Announces what one rects reply (or one session reply's windows) published.
    func finishPaneRectsPublication(_ batch: RemoteTmuxRectsPublicationBatch) {
        guard !batch.published.isEmpty else {
            if batch.resolvedWithoutPublishing { observers.notifyTopologyChanged() }
            return
        }
        prunePaneState(keeping: paneIDsForStatePruning())
        observers.notifyTopologyChanged()
        // Publish first so every mirror surface adopts the verified grid before
        // capture-pane repaints what that grid newly exposed or rewrapped.
        for entry in batch.published {
            repaintPanesTmuxRedrew(from: entry.previous, to: entry.window)
        }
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
            pendingLayouts[windowId] = nil
            // The published tree did not come from this layout, so the next announcement
            // of it is not a repeat.
            rectsQueries.forgetLayout(windowId: windowId)
            record("pane-rects-dropped @\(windowId)")
            finishInitialBatchMember(windowId)
            // Same resolution edge as the garbled-reply drop above: a mirror
            // deferring a divider-hold verdict must see the fetch resolve.
            observers.notifyTopologyChanged()
        }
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

/// What one rects reply, or one session reply, did to the published topology.
struct RemoteTmuxRectsPublicationBatch {
    struct Entry {
        var previous: RemoteTmuxWindow?
        var window: RemoteTmuxWindow
    }
    /// Windows published into `windowsByID`, in reply order.
    var published: [Entry] = []
    /// A pending layout ended without publishing (dropped after its retry); observers
    /// still need the resolution edge.
    var resolvedWithoutPublishing = false
}
