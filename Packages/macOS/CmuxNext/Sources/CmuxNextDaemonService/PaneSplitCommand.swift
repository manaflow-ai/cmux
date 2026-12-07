public import CmuxNextDaemon

/// The daemon side of a pane split: `split` (right or down). A left or up split is `split {before: true}`
/// on a daemon with `split-before-v1`, so the new pane lands on that side in the one split; an older daemon
/// gets `split`, then `swap-pane`.
public struct PaneSplitCommand: Sendable {
    public let pane: PaneID
    public let direction: SplitDirection
    public let options: SpawnOptions
    /// Set for left and up splits: the original pane moves this way.
    public let swapTowards: PaneDirection?
    /// The split the new pane wraps whole (`split-around-v1`, Insert New at a divider), whose last pane is `pane`;
    /// nil splits `pane` alone.
    public let around: SplitID?

    public init(pane: PaneID, direction: SplitDirection, options: SpawnOptions, swapTowards: PaneDirection?, around: SplitID? = nil) {
        self.pane = pane
        self.direction = direction
        var options = options
        options.around = around
        self.options = options
        self.swapTowards = swapTowards
        self.around = around
    }

    /// Sends the split to `daemon` (the pane's own daemon, local or remote)
    /// and returns the new surface. It goes through the command funnel, so
    /// a running action's scope gets one ticket, the failure, and the write
    /// barrier that `action.run` waits for before it answers.
    /// A pane still opening (a split's or Cmd-N's stand-in) is waited for and named by its daemon pane
    /// (``DaemonStore/daemonTarget(_:)``), never refused.
    @MainActor public func send(on daemon: DaemonService) async throws -> SurfaceCreated {
        let direction = direction, options = options, before = placesBefore(on: daemon)
        let swapTowards = before ? nil : swapTowards
        let pane = try await daemon.store.daemonTarget(self.pane)
        return try await daemon.perform("split") { connection in
            let created = try await connection.split(pane, direction: direction, before: before, options: options)
            if let swapTowards { try await connection.swapPane(pane, with: .direction(swapTowards)) }
            return created
        }
    }

    /// Whether the daemon makes this left or up split in the one `split` (`split-before-v1`): the new pane goes
    /// before the pane on the split axis, and no `swap-pane` follows. False for a right or down split.
    @MainActor public func placesBefore(on daemon: DaemonService) -> Bool {
        swapTowards != nil && daemon.supports(DaemonCapability.splitBefore.rawValue)
    }

    /// ``sendIntended(on:provisional:)`` in two steps (Cmd-D, instant-new-surfaces): the
    /// provisional pane is in the store's visible records when this returns, in the caller's
    /// turn, so the window can lay it out in the key's frame; the returned work sends the split.
    @MainActor
    public func intendNow(on daemon: DaemonService, provisional: ProvisionalPane) -> @MainActor () async throws -> SurfaceCreated {
        let transaction = ClientTransactionID.generate()
        // A left or up split shows its pane on that side (``placesBefore(on:)``); ``isOptimistic(on:)`` admits no other.
        let before = placesBefore(on: daemon)
        let provisional = provisional.placed(before: before)
        var options = options
        options.paneID = provisional.paneID
        options.tabID = provisional.tabID
        options.splitID = provisional.splitID
        options.terminalID = TerminalID(rawValue: provisional.terminalID)
        let pane = pane, direction = direction, sent = options
        let atomicSizing = around == nil && daemon.supports(DaemonCapability.splitSizingPolicy.rawValue) ? options.sizing : nil
        // The stand-in's terminal opens in the folder this create sends: its tab shows it from the key's frame.
        let intent = Intent.splitPane(pane: pane, direction: direction, ratio: 0.5,
                                      provisional: provisional.opening(in: options.cwd).wrapping(around).sized(atomicSizing))
        // The target at send time, as New Column and New Row do: a split pressed on a split still in flight names that
        // split's stand-in, which the daemon does not know ("unknown pane"); by the time this goes out (the workspace's
        // creates run in order, each once the store holds the one before) the daemon's pane has taken it over
        // (``DaemonStore/daemonHandle(showing:)``). P0 2026-10-30: a quick second Cmd-D made no pane, 12 of 12.
        let target: @MainActor @Sendable () async throws -> PaneID = {
            if daemon.store.creations.wasCancelled(transaction) { throw PaneSplitCancelled() }
            let resolved: PaneID
            do { resolved = try await daemon.store.daemonTarget(pane) } catch {
                if daemon.store.creations.wasCancelled(transaction) { throw PaneSplitCancelled() }
                throw error
            }
            if daemon.store.creations.wasCancelled(transaction) { throw PaneSplitCancelled() }
            return resolved
        }
        let send = daemon.intendNowReporting("split", intent, transaction: transaction) { connection in
            try await connection.split(try await target(), direction: direction, before: before, options: sent)
        }
        return {
            // A failure is the real one (``NewTerminalTabCommand``, FC-1): the daemon's answer, a lost connection,
            // ``PaneNotReady`` or ``PendingPaneNotCreated``, never a fixed text that hides it.
            let created: SurfaceCreated
            do { created = try await send().get() } catch {
                if daemon.store.creations.wasCancelled(transaction) { throw PaneSplitCancelled() }
                throw error
            }
            daemon.store.creations.noteReply(transaction, surface: created.surface)
            guard !daemon.store.creations.wasCancelled(transaction) else { throw PaneSplitCancelled() }
            // The store holds the daemon's pane before the next create of this workspace resolves its target.
            await daemon.store.applied(transaction, connection: daemon.connection)
            guard !daemon.store.creations.wasCancelled(transaction) else { throw PaneSplitCancelled() }
            return created
        }
    }

    /// The optimistic split (cx-wb5.72). It was off while keys typed after Cmd+D could be lost;
    /// the key route of a pending creation (cx-wb5.76, `CreationInputCoordinator`) fixed the loss.
    public static let optimisticSplitEnabled = true

    /// Whether `daemon` takes the optimistic split for this command: the fast path is on, it serves
    /// the client keys, and the daemon's split lands where the window shows it: a right or down split,
    /// or a left or up one the daemon makes before the pane (``placesBefore(on:)``). A left or up split
    /// on an older daemon swaps the panes after its split, so it waits for the daemon.
    @MainActor public func isOptimistic(on daemon: DaemonService) -> Bool {
        Self.optimisticSplitEnabled && (swapTowards == nil || placesBefore(on: daemon))
            && daemon.supports(DaemonCapability.splitClientKeys.rawValue)
    }
}

/// An optimistic split whose pane the person closed before the daemon made it (CancelledCreation).
public struct PaneSplitCancelled: Error, CustomStringConvertible {
    public var description: String { "the pane closed before the daemon made it" }
}
