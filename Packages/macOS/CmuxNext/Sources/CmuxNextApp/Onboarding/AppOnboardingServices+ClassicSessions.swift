import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextLayout
import CmuxNextOnboarding
import CmuxNextSidebar
import CmuxNextWakeups
import Foundation

/// Classic cmux session import (Leo, cx-aha.5): one workspace at a time, for
/// `workspace.importClassic` (cx-rwlb, cx-1uacm) and for the one-time
/// migration at launch (`AppOnboardingServices+ClassicMigration.swift`).
extension AppOnboardingServices {

    /// Runs Import Workspaces from Classic cmux: every classic workspace not
    /// already open here (the migration ledger knows which ones came over),
    /// with its window, group, color and pin. `progress` hears the share of classic workspaces
    /// handled, 0...1. See ``migrateClassic(_:firstWorkspace:confirmation:progress:)``.
    func importClassicSessions(progress: (@MainActor (Double) -> Void)? = nil) async throws -> ClassicImportSummary? {
        let outcome = try await migrateClassic(.manual, confirmation: { await self.confirmClassicImport($0) }, progress: { update in
            progress?(update.fraction)
        })
        return outcome.confirmed ? outcome.summary : nil
    }

    /// Opens one classic workspace here: a local or SSH workspace with its
    /// splits, terminal tabs in their folders, browser tabs on their pages,
    /// agent sessions in their original terminals, and a local terminal's
    /// scrollback printed above its first prompt. Commands that were running
    /// do not restart. A Cloud VM workspace, an SSH workspace whose host does
    /// not connect, SSH terminals' scrollback and tabs nothing here shows stay
    /// in classic; `summary` names each.
    ///
    /// - Parameters:
    ///   - key: the new workspace's id, which the ledger has already, so a cut-off run can close it.
    /// - Returns: the new workspace's id, or nil when nothing of it comes over.
    func importClassicWorkspace(_ saved: ClassicSessionWorkspace, as key: WorkspaceKey, into target: String, frame: CGRect?,
                                summary: inout ClassicImportSummary, unreachable: inout Set<String>,
                                resumes: inout [SurfaceID: ClassicSessionAgent], on host: DaemonService? = nil) async throws -> String? {
        let windows = services.windows
        let logger = services.daemon.logger
        if saved.cloudVM != nil {
            summary.leftCloudVMs = true
            return nil
        }
        let daemon: DaemonService
        do {
            if let remote = saved.remote, unreachable.contains(remote.sshDestination) { throw DaemonError.notConnected }
            if let host, host.connection != nil { daemon = host } else { daemon = try await classicDaemon(for: saved.remote) }
        } catch {
            summary.leftSSH = true
            if let remote = saved.remote { unreachable.insert(remote.sshDestination) }
            logger.error("classic SSH workspace did not connect: \(String(describing: error), privacy: .public)")
            return nil
        }
        // A workspace with nothing that comes over (only a markdown viewer, or
        // only pages on a daemon without browser tabs) is not opened.
        let browsers = daemon.supports(DaemonCapability.frontendBrowserTabs.rawValue)
        if saved.leftOutPanels { summary.leftTabs = true }
        guard let layout = saved.layout.keeping({ browsers || $0.url == nil }) else { return nil }
        if saved.remote != nil, layout.tabs.contains(where: { $0.scrollback != nil }) { summary.leftSSHScrollback = true }
        var node = WorkspaceBlueprint.Node.pane([]), half: String?
        do {
            node = blueprintNode(layout, replays: saved.remote == nil)
            // Recreated in their saved order: each one after the last loose row. An explicit slot, because the
            // daemon itself puts a new workspace at the `workspaces.newPlacement` slot (after the current one by default).
            var spawn = WorkspaceSpawn(cwd: saved.workingDirectory, name: saved.name)
            spawn.slot = .bottom(anchor: nil)
            spawn.key = key
            // That slot goes through the personal placement queue once the daemon lists the workspace.
            let listed = FirstOutcome<Void>()
            spawn.onListed = { _, _ in listed.resolve(()) }
            // The workspace's first terminal is the first tab's.
            if case .terminal(let cwd, let replay)? = node.tabs.first {
                spawn.cwd = cwd ?? saved.workingDirectory
                if let replay { spawn.env = [WorkspaceBlueprintBuilder.replayKey: replay] }
            }
            let id = try await windows.createWorkspace(spawn, on: daemon, into: target, frame: frame)
            half = id
            guard let connection = daemon.connection else { throw ClassicImportFailure.noDaemon }
            if saved.named == true { _ = try? await connection.renameWorkspace(WorkspaceKey(rawValue: id), to: saved.name, source: .user) } // the person's name: no tab title replaces it
            try await restoreClassicLayout(node, workspaceID: id, browsers: browsers, daemon: daemon, connection: connection)
            resumes = try await restoreClassicTabs(layout, workspaceID: id, target: target, local: saved.remote == nil,
                                                   daemon: daemon, connection: connection)
            // The run sets the workspace's classic group next. A slot placement still queued would land after
            // that, take the workspace out of the group again and delete the group it emptied (#26153).
            await Self.placementLanded(listed, queue: services.personalPlacements, doc: services.sidebarDoc)
            summary.opened += 1
            return id
        } catch {
            // Close the half-made workspace now, unless the person already runs something in it. The next launch makes it again.
            if let half, let ready = try? await connected(daemon) { await HalfMadeWorkspace(half, on: ready).closeUnlessUsed() }
            let replays = node.tabs.compactMap { if case .terminal(_, let r?) = $0 { r } else { nil } }; Task.detached(priority: .utility) { replays.forEach { try? FileManager.checked.removeItem(atPath: $0) } }
            logger.error("classic session import failed: \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// Waits for a new workspace's slot placement: listed (queued) within 5 s, then
    /// through the queue. A workspace whose window went away is never listed. On the
    /// sidebar document the slot is a document move instead (`sidebar.apply`, not the
    /// queue): its reply must come before the group write too (#28425).
    /// `doc`: the app's own sidebar document.
    private static func placementLanded(_ listed: FirstOutcome<Void>, queue: PersonalPlacementQueue, doc: SidebarDocument) async {
        let bound = DemandTimer(owner: "ClassicImport.placementLanded")
        bound.schedule(after: .seconds(5)) { listed.resolve(()) }
        await listed.value()
        bound.cancel()
        await queue.drained()
        let started = ContinuousClock.now
        await doc.store?.settled()
        // The wait this adds per imported workspace, recorded only while a DEBUG bench runs (ClassicUpgradeSimulationPerfTests).
        BenchSpans.mark(Self.documentSettledSpan, milliseconds: BenchSpans.ms(.now - started))
    }

    /// The bench span of ``placementLanded(_:queue:doc:)``'s wait for the sidebar document.
    static let documentSettledSpan = "classicImport.documentSettled"

    /// The daemon a classic workspace opens on: this Mac's, or the one for
    /// its SSH host once connected. Classic's identity file and SSH options
    /// do not come over; `~/.ssh/config` and the SSH agent apply. A machine
    /// the import added and that did not connect is forgotten again.
    private func classicDaemon(for remote: ClassicSessionRemote?) async throws -> DaemonService {
        guard let remote else { return services.daemon }
        if let seam = owner.classicSSH { return try await connected(seam(remote.sshDestination)) }
        let saved = Set(services.machines.ssh.map(\.machineID))
        let session = try services.ssh.connect(destination: remote.sshDestination, session: nil, offerInstall: false)
        do {
            return try await connected(session.daemon)
        } catch {
            if !saved.contains(session.machineID) { await services.ssh.forget(session) }
            throw error
        }
    }

    /// The daemon for `remote`'s host, which connects by itself; not waited
    /// for. The migration starts every host at once with it.
    func startClassicDaemon(for remote: ClassicSessionRemote) throws -> DaemonService {
        if let seam = owner.classicSSH { return try seam(remote.sshDestination) }
        return try services.ssh.connect(destination: remote.sshDestination, session: nil, offerInstall: false).daemon
    }

    /// `daemon` once it has a connection, within 20 seconds: woken by the
    /// connection itself, never by polling.
    func connected(_ daemon: DaemonService) async throws -> DaemonService {
        if daemon.connection != nil { return daemon }
        // The first of the connection appearing, the twenty-second SSH connect limit and
        // cancellation resumes the wait once (no task group waits for a loser).
        let outcome = FirstOutcome<Bool>()
        let watch = Task { @MainActor in
            for await ready in ObservationStream({ daemon.connection != nil }) where ready {
                outcome.resolve(true)
                return
            }
        }
        let bound = DemandTimer(owner: "ClassicImport.sshConnect")
        bound.schedule(after: .seconds(20)) { outcome.resolve(false) }
        let ready = await withTaskCancellationHandler {
            await outcome.value()
        } onCancel: {
            outcome.resolve(false)
        }
        watch.cancel()
        bound.cancel()
        try Task.checkCancellation()
        guard ready, daemon.connection != nil else { throw DaemonError.notConnected }
        return daemon
    }

    /// Rebuilds the imported topology through the same daemon builder used by
    /// workspace duplication. It preserves pane splits, tab order, working
    /// directories, pages and replayed scrollback; no saved command runs.
    private func restoreClassicLayout(_ node: WorkspaceBlueprint.Node, workspaceID: String, browsers: Bool,
                                      daemon: DaemonService, connection: DaemonConnection) async throws {
        let blueprint = WorkspaceBlueprint(
            name: workspaceID,
            color: nil,
            icon: nil,
            screens: [WorkspaceBlueprint.Screen(name: nil, columns: [
                WorkspaceBlueprint.Column(width: nil, root: node)
            ])]
        )
        let engine: BrowserEngine = if case .open(let choice) = services.cache.browserTabs.resolve(requested: nil) {
            choice.engine
        } else {
            .webkit
        }
        var builder = WorkspaceBlueprintBuilder(
            daemon: daemon, connection: connection,
            key: WorkspaceKey(rawValue: workspaceID),
            browsers: browsers,
            defaultEngine: engine,
            targetSize: servicesSinglePaneTerminalSize(services, in: nil)
        )
        // A replaying terminal names its own environment: this Mac's terminal one.
        if daemon.isLocal { builder.replayEnvironment = await services.environment.terminalEnvironmentProvider(prefersGhosttyTerm: { [weak services] in services?.settings?.snapshot.terminalTerm == .xtermGhostty })() }
        try await builder.build(blueprint)
    }

    /// The blueprint of `layout`. With `replays` (a local workspace), a
    /// terminal with scrollback gets it as a private replay file.
    private func blueprintNode(_ layout: ClassicSessionLayout, replays: Bool) -> WorkspaceBlueprint.Node {
        switch layout {
        case .pane(let pane):
            return .pane(pane.tabs.map { tab in
                tab.url.map { .browser(url: $0, engine: nil) }
                    ?? .terminal(cwd: tab.agent?.workingDirectory ?? tab.workingDirectory,
                                 replay: replays ? replayFile(tab.scrollback) : nil)
            })
        case .split(let orientation, let ratio, let first, let second):
            return .split(
                direction: orientation == .horizontal ? .right : .down,
                ratio: ratio,
                a: blueprintNode(first, replays: replays),
                b: blueprintNode(second, replays: replays)
            )
        }
    }

    /// `scrollback` (the daemon's replay text) written for its terminal's shell to print once
    /// (`CMUX_RESTORE_SCROLLBACK_FILE`); nil when there is none or it cannot be written (the terminal then starts empty).
    private func replayFile(_ scrollback: String?) -> String? {
        guard let scrollback, !scrollback.isEmpty else { return nil }
        do {
            return try Self.writeReplay(scrollback).path
        } catch {
            services.daemon.logger.error("classic scrollback not written: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Writes `text` to a new file only this user can read, in a folder only this user can open,
    /// under `directory` (the user's temporary folder).
    nonisolated static func writeReplay(_ text: String, in directory: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let folder = directory.appendingPathComponent("cmux-next-scrollback", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let file = folder.appendingPathComponent(UUID().uuidString.lowercased())
        guard FileManager.default.createFile(atPath: file.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path])
        }
        return file
    }

    /// Match within each pane. A terminal that exited during creation must never shift a resume or a title to a
    /// different terminal: its pane keeps its own titles, and the workspace still comes over. Restores selection too.
    private func restoreClassicTabs(_ layout: ClassicSessionLayout, workspaceID: String, target: String, local: Bool,
                                    daemon: DaemonService, connection: DaemonConnection) async throws -> [SurfaceID: ClassicSessionAgent] {
        let key = WorkspaceKey(rawValue: workspaceID)
        guard let screen = try await daemon.shape(of: key, after: connection)?.screens.first else { throw ClassicImportFailure.layoutChanged }
        guard screen.layout.paneIDs.count == layout.panes.count else { return [:] }
        var resumes: [SurfaceID: ClassicSessionAgent] = [:]
        for (paneID, saved) in zip(screen.layout.paneIDs, layout.panes) {
            guard let pane = screen.panes.first(where: { $0.handle == paneID }), pane.surfaces.count == saved.tabs.count else { continue }
            for (surface, tab) in zip(pane.surfaces, saved.tabs) {
                if local, tab.url == nil, let agent = tab.agent, agent.autoResume != nil {
                    resumes[surface] = agent
                }
                guard let title = tab.title, !title.isEmpty else { continue }
                if tab.url != nil { try? await connection.renameTab(surface, to: title) } else { try? await daemon.renameTab(surface, to: title, in: key, on: connection) }
            }
            if pane.surfaces.indices.contains(saved.selectedTab), let model = daemon.store.pane(paneID),
               let tab = daemon.store.tab(surface: pane.surfaces[saved.selectedTab]) {
                services.windows.states[target]?.selection.select(tab.id, in: model.id)
            }
        }
        return resumes
    }
}

extension AppOnboardingServices {
    /// Restores classic's per-window Dock into the window's right dock, hidden by default until Cmd-Opt-B opens it
    /// (cmux#74660). Runs quietly so it never takes focus from the window's selected stage workspace.
    func makeClassicDock(_ saved: ClassicSessionWorkspace, window index: Int, run: ClassicMigrationRunState<DaemonService>) async throws {
        // A Dock occupies a slot in the migration plan and advances the same
        // progress counter as an ordinary workspace.
        defer { run.handled() }
        let frame = index == 0 ? nil : run.plan.windows[index].frame(onScreens: NSScreen.screens.map(\.visibleFrame))
        let client = run.client, target = run.targets[index]
        let key = WorkspaceKey.generate() // recorded before the daemon has it, as in makeClassicWorkspace
        try await client.record(.workspace(key: saved.key, stage: .pending, nextWorkspace: key.rawValue))
        var summary = ClassicImportSummary(), unreachable = run.unreachable
        defer { run.outcome.summary.merge(summary); run.unreachable.formUnion(unreachable) }
        let quiet = ActionRunScope(origin: .user, allowsViewChange: false)
        let made: String?
        var resumes: [SurfaceID: ClassicSessionAgent] = [:]
        do {
            made = try await ActionRunScope.$current.withValue(quiet) { // concurrency-allow: binds quiet claim inside this run's task
                try await importClassicWorkspace(saved, as: key, into: target, frame: frame, summary: &summary,
                                                 unreachable: &unreachable, resumes: &resumes)
            }
        } catch {
            run.lastError = error; run.outcome.failures[saved.key] = String(describing: error)
            return
        }
        guard let made else { return }
        if let controller = services.windows.controller(for: target) {
            controller.frameDockWhenReported(made, at: .right, hidden: true, isSidebarPanel: true)
        } else if let state = services.windows.states[target] {
            state.docks.dock(made, at: .right, hidden: true, isSidebarPanel: true)
            services.windows.recordSaver.stateDidChange(state)
        }
        try await client.record(.workspace(key: saved.key, stage: .done, nextWorkspace: made, resumes: resumes))
        run.outcome.opened.append(made)
        if run.parksBackgroundTerminals { await parkClassicTerminals(of: made, saved: saved) }
    }

    /// Whether `ready` holds, now or within 5 s, woken by the store's own changes.
    private static func awaitStore(_ ready: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        if ready() { return true }
        let outcome = FirstOutcome<Bool>()
        let watch = Task { @MainActor in
            for await done in ObservationStream(ready) where done {
                outcome.resolve(true)
                return
            }
        }
        // A bounded wait: the daemon's event normally lands within one turn.
        let bound = DemandTimer(owner: "ClassicMigration.awaitStore")
        bound.schedule(after: .seconds(5)) { outcome.resolve(false) }
        let done = await outcome.value()
        watch.cancel()
        bound.cancel()
        return done || ready()
    }

    /// Makes the plan's new groups (reusing ones an earlier run made) and
    /// returns cmux-next group ids by classic group id. Needs the daemon's
    /// state resources; on an older daemon workspaces come over loose.
    func makeClassicGroups(_ groups: [ClassicMigrationPlan.Group], client: ClassicImportClient) async -> [String: WorkspaceGroupID] {
        var made: [String: WorkspaceGroupID] = [:]
        let local = services.machines.local
        guard let connection = local.connection, local.store.servesStateResources else { return [:] }
        for group in groups {
            if let existing = group.existing {
                made[group.classic.id] = WorkspaceGroupID(rawValue: existing)
                continue
            }
            do {
                let name = SidebarGroup.named(group.classic.name)
                var id = GroupID.make().rawValue
                if connection.supportsProfiles { // recorded before it is made, as a workspace
                    try await client.record(.group(classic: group.classic.id, next: id))
                    _ = try await connection.createPersonalGroup(name: name, id: WorkspaceGroupID(rawValue: id), room: .defaultProfile, color: group.classic.color, index: Int(Int32.max))
                } else {
                    id = try await connection.state.createWorkspaceGroup(name: name, room: nil, color: group.classic.color, index: Int(Int32.max)).id
                    try await client.record(.group(classic: group.classic.id, next: id))
                }
                made[group.classic.id] = WorkspaceGroupID(rawValue: id)
                try await connection.state.restoreGroupLook(id, collapsed: group.classic.collapsed,
                                                            icon: local.supports(DaemonCapability.workspaceGroupIcon.rawValue) ? group.classic.icon : nil,
                                                            pinned: local.supports(DaemonCapability.workspaceGroupPin.rawValue) && group.classic.pinned)
            } catch {
                services.daemon.logger.error("classic group not made: \(String(describing: error), privacy: .public)")
            }
        }
        return made
    }

    /// The workspace's classic color, pin and group, on its new cmux-next workspace.
    func applyClassicIdentity(_ saved: ClassicSessionWorkspace, to id: String, groups: [String: WorkspaceGroupID]) async {
        let local = services.machines.local
        let store = local.store
        // The create returns before the store mirrors the new workspace: its look would be dropped.
        guard await Self.awaitStore({ store.workspace(id: id)?.key != nil }),
              let connection = local.connection, let key = store.workspace(id: id)?.key else {
            services.daemon.logger.error("classic workspace look not kept: \(id, privacy: .public) never showed")
            return
        }
        do {
            if let color = saved.color {
                try await connection.state.setWorkspaceIdentity(key, resource: store.stateResourceID(workspace: key), color: .set(color))
            }
            if saved.pinned, local.supports(DaemonCapability.workspacePin.rawValue) {
                _ = try await connection.setWorkspaceMetadata(key, pinned: true)
            }
            if let session = store.registryID, store.servesStateResources, case let group = saved.groupID.flatMap({ groups[$0] }), case let index = group.flatMap({ store.personal.index(afterLastMemberOf: $0, moving: key.rawValue, session: session) }) {
                try await connection.state.placePersonalWorkspace(session: session, key: key, resource: store.personalStateID(session: session, key: key), group: group.map { .set($0) } ?? .clear, index: index)
                await local.appliedThroughReply(on: connection, after: "classic group") // the next member's index reads this row (#28425); a loose one always leaves its create's group (#37161): the store can trail that row
                if index == nil, let row = store.workspace(id: id) { await services.sidebarDoc.placeLast(row, session: session) } // loose, or its group's first
            }
        } catch {
            services.daemon.logger.error("classic workspace look not kept: \(String(describing: error), privacy: .public)")
        }
    }
}

private enum ClassicImportFailure: Error {
    /// The new workspace's daemon has no connection to build its panes on.
    case noDaemon
    case layoutChanged
}
