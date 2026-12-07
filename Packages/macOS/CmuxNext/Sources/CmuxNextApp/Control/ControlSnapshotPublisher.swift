import AppKit
import CmuxNextControl
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextFocusUI
import Observation
import os

/// Publishes the control snapshot (architecture.md 5a) when a reader needs it: a change only marks the snapshot stale,
/// and the next read builds it (`ControlSnapshotStore.fresh`, `snapshot(where:)`), once for any number of changes. A
/// read waiting on its write barrier (`hasWaiters`) gets each change built at once. With no control client nothing is
/// built: each change built the snapshot on the next display frame. A build maps only the workspaces whose entries
/// went stale (``ControlWorkspaceInfoCache``).
///
/// The build runs inside Observation tracking (one armed at a time, `SingleArmedTracking`), so any daemon record, window
/// state, focus, or settings property it read marks the snapshot stale inside the mutation; key-window changes (not
/// observable) and every main-actor work queue frame mark it explicitly. Connection tasks never touch main-actor state.
///
/// The daemon sequences (read-your-writes barriers) are tracked apart from the build: a daemon batch
/// that changes nothing the topology shows (busy terminals' activity, a status tick elsewhere) only
/// moves the published sequences, in O(sessions), instead of mapping the topology again (every batch
/// rebuilt it: perf-lead.md issue 5, the main thread under load).
@MainActor
final class ControlSnapshotPublisher {
    private let router: ControlRouter
    private unowned let services: AppServices
    /// Where the key-window and app-activation changes come from: the app's `NotificationCenter.default`. A test
    /// passes its own, so the windows other tests in the process open, key and close never publish its snapshot.
    private let notifications: NotificationCenter
    private var isStopped = false
    private var observers: [MainActorObservation] = []
    /// Per-workspace control values kept between publishes (cx-9c8m); a stale entry marks the snapshot stale at once.
    let workspaceInfos: ControlWorkspaceInfoCache
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "control.snapshot")
    /// Something the last build read changed since it ran. Set in the observation callback, which runs
    /// synchronously inside the mutation, so a sequence change that follows in the same batch sees it.
    /// An atomic flag: the callback is not main-actor isolated.
    nonisolated private let topologyDirty = Atomic<Bool>(false)
    private let tracking = SingleArmedTracking() // each stale CLI read armed another one (cmuxterm-hq#6338, stack 2)
    /// Topology builds and sequence-only publishes since start (tests, debug).
    private(set) var builds = 0
    private(set) var sequencePublishes = 0

    /// `frames` is not used: no publish waits for a display frame (a read builds the snapshot, a waiter's change at once).
    init(router: ControlRouter, services: AppServices, frames _: any ControlFrameSource, notifications: NotificationCenter = .default) {
        self.router = router
        self.services = services
        self.notifications = notifications
        workspaceInfos = ControlWorkspaceInfoCache { [snapshots = router.snapshots] in snapshots.markStale() }
    }

    func start() {
        workspaceInfos.onStale = { [weak self] in self?.modelChanged() }
        // Read-your-writes for local state: a CLI mutation's effect on focus or selection is in the snapshot before
        // the next request is read. A work-queue frame only marks the snapshot stale; the next read builds it
        // (`ControlSnapshotStore.fresh`), once for any number of frames, and a read waiting on its barrier now.
        router.workQueue.setAfterFrame { [weak self] in self?.workQueueFrameRan() }
        router.snapshots.setRefresher { [weak self] in await self?.publishIfStale() }
        let center = notifications
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification,
                     NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            observers.append(MainActorObservation(name, center: center) { [weak self] in
                self?.router.snapshots.markStale()
                self?.modelChanged()
            })
        }
        publishNow()
        observeSequences()
    }

    func stop() {
        isStopped = true
        router.workQueue.setAfterFrame(nil)
        router.snapshots.setRefresher(nil)
        observers.removeAll()
    }

    /// A control work-queue frame ran (a CLI call changed main-actor state): mark the snapshot stale; build it now
    /// only for a read waiting on its write barrier.
    private func workQueueFrameRan() {
        router.snapshots.markStale()
        if router.snapshots.hasWaiters { publishNow() }
    }

    /// A read found the snapshot stale: build and publish it, unless a publish since did.
    private func publishIfStale() {
        if router.snapshots.isStale { publishNow() }
    }

    /// Something the snapshot shows changed (marked stale where it changed): a read waiting on its write barrier gets it
    /// built on this turn. Any other read builds it when it comes.
    private func modelChanged() {
        if router.snapshots.hasWaiters { publishNow() }
    }

    /// Builds the topology and publishes it now.
    func publishNow() {
        guard !isStopped else { return }
        let started = ContinuousClock.now
        let asOf = router.snapshots.staleMarks // a change during the build stays stale
        builds += 1
        topologyDirty.store(false, ordering: .releasing)
        // What the build walks unobserved: the windows, each one's mounted content and panes, and the active window.
        let shape = services.windows.controllers.flatMap { [ObjectIdentifier($0)] + ($0.content.map { [ObjectIdentifier($0)] + $0.panes.values.map { ObjectIdentifier($0) }.sorted() } ?? []) }
        // Chat titles first, outside the tracking (each workspace's own tracking marks them stale): a nested build copies
        // the outer access list, and the outer tracking then woke on every tab field a title read.
        _ = TabSearchFactsBuilder.titles(services, cache: workspaceInfos)
        let (built, settings, tabSearch) = tracking.track(shape: shape + (services.windows.active.map { [ObjectIdentifier($0)] } ?? [])) {
            (Self.topology(services, cache: workspaceInfos, sequences: false), services.settings?.snapshot.root, TabSearchFactsBuilder.facts(services, cache: workspaceInfos))
        } onChange: { [weak self, snapshots = router.snapshots] in
            // Runs synchronously inside the mutation: the next read builds it, whatever made the change. Marked before
            // the waiters are read: a reader that starts waiting after this sees the mark and asks for the build itself.
            self?.topologyDirty.store(true, ordering: .releasing)
            snapshots.markStale()
            if snapshots.hasWaiters { Task { @MainActor in self?.modelChanged() } }
        }
        // Outside the tracking: a sequence alone never rebuilds (observeSequences).
        var topology = built
        Self.applySequences(to: &topology, services)
        router.snapshots.publish(rebuilt: true, asOf: asOf) { snapshot in
            snapshot.topology = topology
            snapshot.settings = settings
            snapshot.tabSearch = tabSearch
        }
        let elapsed = ContinuousClock.now - started
        // The cache keeps the tab count as entries change: no walk of every tab per publish.
        DebugTimings.controlPublished(tabs: workspaceInfos.tabCount, elapsed)
        if elapsed > .milliseconds(2) {
            logger.debug("control snapshot took \(elapsed.components.attoseconds / 1_000_000_000_000_000) ms for \(self.workspaceInfos.tabCount) tabs")
        }
    }

    /// Re-arms the daemon sequence observation: each applied batch either rides on the pending
    /// topology publish or moves only the published sequences.
    private func observeSequences() {
        guard !isStopped else { return }
        withObservationTracking { // one value per store (`sequenceFacts`), not its sequence, load and identity
            for daemon in services.machines.daemons { _ = daemon.store.sequenceFacts }
        } onChange: { [weak self] in
            Task { @MainActor in self?.sequencesChanged() }
        }
    }

    private func sequencesChanged() {
        guard !isStopped else { return }
        observeSequences()
        // A pending topology change (observed, or a work-queue frame's) is not covered by a sequence-only publish:
        // it would show the new sequences beside the old topology.
        if topologyDirty.load(ordering: .acquiring) || router.snapshots.isStale {
            // A topology change is pending: its publish reads the sequences as they are then. A read
            // waiting on its write barrier gets it on this turn.
            if router.snapshots.hasWaiters { publishNow() }
            return
        }
        // Nothing the topology shows changed since the last build: only the sequences move.
        sequencePublishes += 1
        var sequences = ControlTopology()
        Self.applySequences(to: &sequences, services)
        router.snapshots.publish { snapshot in
            snapshot.topology.daemonSequence = sequences.daemonSequence
            snapshot.topology.sessionSequences = sequences.sessionSequences
        }
    }

    /// The home daemon's and each loaded remote session's applied sequence, into `topology`.
    static func applySequences(to topology: inout ControlTopology, _ services: AppServices) {
        topology.daemonSequence = services.daemon.store.appliedSequence
        for daemon in services.machines.remoteDaemons where daemon.store.isLoaded {
            topology.sessionSequences[ControlSessions.key(daemon)] = daemon.store.appliedSequence
        }
    }

    /// The topology of every machine, window and focus as of now (also
    /// what Search Tabs lists in the palette). `sequences: false` leaves the daemon sequences at 0
    /// (the publisher reads them outside its tracking).
    static func topology(_ services: AppServices, cache: ControlWorkspaceInfoCache? = nil, sequences: Bool = true) -> ControlTopology {
        let windows: WindowManager = services.windows
        let selectedTab: (PaneModel) -> String? = { [services] pane in services.paneController(for: pane)?.selectedTab?.id }
        let pages = services.controlPageFacts
        // With the cache, map only changed workspaces and the panes whose app facts can be set: those a window
        // mounts (`paneController(for:)`) and those with page tabs (9% of main at 400 workspaces, a576 churn bench).
        let scope = cache.map { _ in ControlAppFactScope(paneIDs: services.pages.paneKeys
            + windows.controllers.flatMap { $0.content?.panes.values.map(\.pane.id) ?? [] }) }
        var topology = ControlTopology(store: services.daemon.store, selectedTab: selectedTab, pages: pages, cache: cache, scope: scope)
        if case .unavailable(let error) = services.daemon.startup { topology.daemonFailure = error.description }
        if sequences { topology.daemonSequence = services.daemon.store.appliedSequence }
        topology.isSettling = topology.daemonFailure == nil && services.windowHomes.settle.isSettling(store: services.daemon.store) // Home docks only on a live daemon
        let machines = services.machines
        // Remote sessions' workspaces, qualified by session (data-model.md 1.3).
        topology.sessions = ControlSessions.sessions(machines: machines)
        var slots: Set<String> = [ControlWorkspaceInfoCache.homeSlot]
        for daemon in machines.remoteDaemons where daemon.store.isLoaded {
            let (session, machine) = (ControlSessions.key(daemon), daemon.machineID)
            if sequences { topology.sessionSequences[session] = daemon.store.appliedSequence }
            let slot = slots.insert("\(session)|\(machine)").memberAfterInsert
            topology.workspaces += ControlTopology.workspaces(of: daemon.store, cache: cache, slot: slot, scope: scope,
                                                              selectedTab: selectedTab, pages: pages) { info in
                (info.sessionID, info.machine) = (session, machine)
            }
        }
        cache?.retainLists(slots)
        // With the local daemon down, the remote sessions' workspaces are the
        // whole tree: resolve their public ids instead of passing them through.
        if !topology.isLoaded, topology.daemonFailure != nil, machines.remoteDaemons.contains(where: { $0.store.isLoaded }) {
            (topology.isLoaded, topology.isProvisional) = (true, false)
        }
        topology.windows = windows.controllers.map { controller in
            // One order for every reader: the sidebar's (`SidebarModel.workspaceOrder`), kept per structural change of its
            // rows (a move republishes it, a row's content patch does not); membership moves only on join or leave.
            let (model, joined) = (controller.sidebar.model, windows.registry.members(of: controller.state.id))
            let ordered = { model.workspaceOrder.ordering(joined) }
            let members = cache?.memo("order:" + controller.state.id, key: [joined, [String(model.observedSectionsRevision)]],
                                      build: ordered) ?? ordered()
            var info = ControlWindowInfo(id: controller.state.id, workspaceID: controller.state.workspaceID, workspaceIDs: members,
                                         isKey: controller.window?.holdsKeyboard(key: NSApp.keyWindow) ?? false, isVisible: controller.window?.isVisible ?? false,
                                         focusedPaneID: controller.focusedPane?.pane.id)
            // What the user sees: windows kept off screen until a machine reports one of their workspaces are hidden,
            // and the count is the sidebar's (current room, reported by a machine).
            info.isHidden = windows.awaitingContent[controller.state.id] != nil
            // Kept between publishes (rooms, pins and per-workspace reads stay
            // out of the publisher's own tracking): O(windows) when unchanged.
            let profile = controller.state.profileID
            let visible = {
                WindowProfiles.visible(members, profile: profile, machines: machines).filter { machines.workspace(id: $0) != nil }
            }
            info.visibleWorkspaceIDs = cache?.memo("window:" + controller.state.id, key: [members, [profile.rawValue]],
                                                   build: visible) ?? visible()
            return info
        }
        cache?.retainMemos(Set(windows.controllers.flatMap { ["window:" + $0.state.id, "order:" + $0.state.id] }))
        if let active = windows.active {
            let pane = active.focusedPane
            // The strip's selected tab: a daemon tab, or an internal page
            // (Settings, Keyboard Shortcuts) or session browser tab the
            // daemon does not hold, as debug.focus reports it (nxdog53).
            topology.focus = ControlFocus(windowID: active.state.id, workspaceID: active.state.workspaceID,
                                          paneID: pane?.pane.id, tabID: pane?.selectedTab?.id ?? pane?.stripModel.selectedID?.rawValue)
        }
        return topology
    }
}
