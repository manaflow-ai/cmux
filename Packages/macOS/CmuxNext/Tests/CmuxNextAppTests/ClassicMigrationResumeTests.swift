import CmuxNextAppCore
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextOnboarding
import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// An update from classic cut off partway (the app killed, the daemon and its terminals still running) and finished by
/// the next launch.
extension ClassicMigrationTests {
    /// Classic's window with `names` in that order, those in `one` in its first group and those in `two` in its second.
    static func mixed(_ json: inout [String: Any], _ names: [String], one: Set<String>, two: Set<String>) {
        guard var windows = json["windows"] as? [[String: Any]], var tabs = windows[0]["tabManager"] as? [String: Any],
              let plain = (tabs["workspaces"] as? [[String: Any]])?.first,
              let groups = tabs["workspaceGroups"] as? [[String: Any]], var second = groups.first else { return }
        second["id"] = "33333333-3333-4333-8333-333333333333"
        second["name"] = "Second"
        tabs["workspaceGroups"] = [groups[0], second]
        tabs["workspaces"] = names.enumerated().map { index, name in
            var workspace = plain
            workspace["stableId"] = "BBBBBBBB-0000-4000-8000-00000000000\(index)"
            workspace["workspaceId"] = "CCCCCCCC-0000-4000-8000-00000000000\(index)"
            workspace["customTitle"] = name
            workspace["groupId"] = one.contains(name) ? groups[0]["id"] : two.contains(name) ? second["id"] : nil
            return workspace
        }
        tabs["selectedWorkspaceIndex"] = 0
        windows[0]["tabManager"] = tabs
        json["windows"] = [windows[0]]
    }

    private static let order = ["alpha", "in one", "in one b", "beta", "in two", "gamma", "delta"]

    private func mixedMac() throws -> Mac {
        try Mac { Self.mixed(&$0, Self.order, one: ["in one", "in one b"], two: ["in two"]) }
    }

    /// The names in `window`'s sidebar, top to bottom.
    private func rows(_ services: AppServices, _ window: String) async -> [String] {
        await services.placementsSettled()
        return services.sidebarRows(window: window).compactMap { services.daemon.store.workspace(id: $0)?.name }
    }

    /// The update's own launch, whose connection goes once three workspaces are done (or as soon as `cut` holds), and
    /// the next launch's connection to the same daemon. Returns the starting workspace the first launch made and its window.
    private func cutOff(_ mac: Mac, _ services: AppServices,
                        when cut: (@MainActor @Sendable (DaemonStore) -> Bool)? = nil) async throws -> (start: String, window: String) {
        let onboarding = services.onboarding
        let defaults = try #require(UserDefaults(testSuiteName: "cn-migrate-resume-\(UUID().uuidString)"))
        onboarding.firstLaunchDefaults = defaults
        FirstLaunchOnboarding(defaults: defaults).recordClassicUpgrade()
        onboarding.classicMigrationConfirmation = nil
        let window = try #require(services.windows.active?.state.id)
        let start = try await services.windows.createWorkspace(WorkspaceSpawn(), into: window)
        onboarding.classicRestoreProgress = ClassicRestoreProgressCoordinator(
            modal: { nil }, showPanel: { _ in },
            updatePanel: { if cut == nil, $0.handled == 3 { services.daemon.shutdownConnection() } }, dismissPanel: {})
        let watch = cut.map { cut in
            Task { @MainActor in
                for await now in ObservationStream({ cut(services.daemon.store) }) where now {
                    services.daemon.shutdownConnection()
                    return
                }
            }
        }
        let restored = await AppOnboardingServices(owner: onboarding).migrateClassicAtLaunch(firstWorkspace: start)
        watch?.cancel()
        #expect(restored && FirstLaunchOnboarding(defaults: defaults).classicRestorePending)
        let ledger = try mac.readLedger(), done = ledger.workspaces.values.filter { $0.stage == "done" }.count
        #expect(ledger.state == "inProgress" && (cut != nil || done >= 3) && done <= Self.order.count, "fixture: not cut off partway: \(ledger)")

        services.daemon.start(makeConnection: try #require(mac.connect))
        let deadline = ContinuousClock.now + .seconds(30)
        while (try? await services.daemon.appliedThroughSyncBarrier()) == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        _ = try await services.daemon.appliedThroughSyncBarrier()
        return (start, window)
    }

    /// The launch that finishes the update; returns how often its progress showed.
    private func finish(_ services: AppServices) async -> Int {
        var shown = 0
        services.onboarding.classicRestoreProgress = ClassicRestoreProgressCoordinator(
            modal: { nil }, showPanel: { _ in shown += 1 }, updatePanel: { _ in }, dismissPanel: {})
        let restored = await AppOnboardingServices(owner: services.onboarding).migrateClassicAtLaunch(firstWorkspace: nil)
        // The launch makes no other offer while it finishes the update: no "Bring your setup" over the restore.
        #expect(restored)
        _ = try? await services.daemon.appliedThroughSyncBarrier()
        return shown
    }

    /// The finished update looks as an uninterrupted one: classic's order, no starting workspace, progress shown while
    /// it ran, and later launches make their usual offers again.
    @Test func aCutOffUpdateFinishesAsAnUninterruptedOne() async throws {
        let mac = try mixedMac()
        _ = try await launch(mac, answer: .unanswered) { services in
            let (start, window) = try await cutOff(mac, services)
            #expect(services.daemon.store.workspace(id: start) != nil)
            #expect(await finish(services) > 0, "the resumed restore showed no progress")
            let names = await rows(services, window).filter(Self.order.contains)
            #expect(names == Self.order, "\(names)")
            if services.daemon.store.workspace(id: start) != nil {
                let left = HalfMadeWorkspace(recorded: HalfMadeWorkspace(start, on: services.daemon).recorded, on: services.daemon)
                let why = await left.closeUntouched(windows: services.windows.registry.value.windows.map(\.ownedIDs))
                Issue.record("the empty starting workspace stayed: \(why ?? "a second try closed it")")
            }
            #expect(await !AppOnboardingServices(owner: services.onboarding).migrateClassicAtLaunch(firstWorkspace: nil))
        }
        let ledger = try mac.readLedger()
        #expect(ledger.state == "completed" && ledger.runs == 2, "\(ledger)")
    }

    /// The app's copy of the sidebar may trail a group write on a busy Mac: the group's row moves, and the workspace
    /// stays in its group. No wait between the write and the move, so the copy still shows the workspace loose.
    @Test func aGroupsFirstWorkspaceStaysInItWhenTheSidebarTrails() async throws {
        let mac = try mixedMac()
        _ = try await launch(mac, answer: .unanswered) { services in
            let store = services.daemon.store, connection = try #require(services.daemon.connection)
            let window = try #require(services.windows.active?.state.id), session = try #require(store.registryID)
            for turn in 0..<5 {
                let id = try await services.windows.createWorkspace(WorkspaceSpawn(cwd: mac.root.path, name: "member \(turn)"), into: window)
                _ = try await services.daemon.appliedThroughSyncBarrier()
                await services.placementsSettled()
                let row = try #require(store.workspace(id: id)), key = try #require(row.key)
                let group = WorkspaceGroupID(rawValue: GroupID.make().rawValue)
                _ = try await connection.createPersonalGroup(name: "Group \(turn)", id: group, room: .defaultProfile, color: nil, index: Int(Int32.max))
                try await connection.state.placePersonalWorkspace(session: session, key: key, resource: store.personalStateID(session: session, key: key), group: .set(group), index: nil)
                await services.sidebarDoc.placeLast(row, in: group, session: session)
                _ = try await services.daemon.appliedThroughSyncBarrier()
                await services.placementsSettled()
                let records = try #require(services.sidebarDoc.store?.records)
                let item = try #require(records.items.values.first { $0.body.workspace?.workspaceID == row.resourceID?.rawValue }, "no row for member \(turn)")
                #expect(item.parent != nil && item.parent == records.groupItem(personal: group.rawValue), "member \(turn) left its group")
            }
        }
    }

    /// Resumed agents notify while the restore still makes workspaces (one before it was in its group ended loose at the
    /// top): nothing moves until the restore ends, and a notification after it moves its workspace as ever.
    @Test func agentsThatNotifyDuringTheRestoreMoveNothing() async throws {
        let mac = try mixedMac()
        _ = try await launch(mac, answer: .unanswered) { services in
            let onboarding = services.onboarding, store = services.daemon.store
            let defaults = try #require(UserDefaults(testSuiteName: "cn-migrate-notify-\(UUID().uuidString)"))
            onboarding.firstLaunchDefaults = defaults
            FirstLaunchOnboarding(defaults: defaults).recordClassicUpgrade()
            onboarding.classicMigrationConfirmation = nil
            services.notifications.services = services
            let window = try #require(services.windows.active?.state.id)
            var notified = 0
            let agents = Task { @MainActor in
                for await _ in ObservationStream({ store.workspaces.map(\.name) }) where onboarding.classicRestoreProgress.isRestoring {
                    for workspace in store.workspaces where Self.order.contains(workspace.name) {
                        notified += 1
                        services.notifications.moveToTop(workspace, finishedTurn: true)
                    }
                }
            }
            _ = await AppOnboardingServices(owner: onboarding).migrateClassicAtLaunch(firstWorkspace: nil)
            agents.cancel()
            #expect(notified > 0, "fixture: nothing notified during the restore")
            let names = await rows(services, window).filter(Self.order.contains)
            #expect(names == Self.order, "\(names)")

            let delta = try #require(store.workspaces.first { $0.name == "delta" })
            services.notifications.moveToTop(delta, finishedTurn: true)
            let after = await rows(services, window).filter(Self.order.contains)
            #expect(after != Self.order, "a notification after the restore moved nothing")
        }
    }

    enum JustMade: String, CaseIterable, Sendable {
        case first = "alpha", grouped = "in one b", loose = "beta", dock = "Dock", group = "Second"
    }

    /// The app goes right after the daemon made something, before the import heard back: the next launch still knows it
    /// as the import's own, so it is there once and not twice.
    @Test(arguments: JustMade.allCases)
    func whatTheDaemonHadJustMadeComesBackOnce(_ last: JustMade) async throws {
        let mac = try Mac {
            Self.mixed(&$0, Self.order, one: ["in one", "in one b"], two: ["in two"])
            guard var windows = $0["windows"] as? [[String: Any]] else { return }
            let panel = "11111111-1111-1111-1111-111111111111"
            let terminal: [String: Any] = ["id": panel, "type": "terminal", "title": "lazygit", "terminal": [String: Any]()]
            let layout: [String: Any] = ["type": "pane", "pane": ["panelIds": [panel]]]
            windows[0]["dock"] = ["layout": layout, "panels": [terminal]] as [String: Any]
            $0["windows"] = windows
        }
        _ = try await launch(mac, answer: .unanswered) { services in
            let store = services.daemon.store, name = last.rawValue
            let (_, window) = try await cutOff(mac, services) { store in
                last == .group ? store.personal.groups.contains { $0.name == name } : store.workspaces.contains { $0.name == name }
            }
            if last != .group {
                #expect(store.workspaces.filter { $0.name == name }.count == 1, "fixture: \(name) was not made before the cut")
                #expect(try mac.readLedger().workspaces.values.contains { $0.stage == "pending" }, "fixture: \(name) was finished")
            }
            _ = await finish(services)
            let names = await rows(services, window).filter(Self.order.contains)
            #expect(names == Self.order, "\(names)")
            #expect(store.workspaces.filter { $0.name == "Dock" }.count == 1, "\(store.workspaces.map(\.name))")
            let groups = store.personal.groups.map(\.name).sorted()
            #expect(groups == ["Backend", "Second"], "\(groups)")
        }
        let ledger = try mac.readLedger()
        #expect(ledger.state == "completed" && ledger.runs == 2, "\(ledger)")
    }

    /// What the next run closes to make again: a half-made workspace nobody typed in.
    @Test func aHalfMadeWorkspaceSomeoneTypedInIsNotClosed() async throws {
        let mac = try mixedMac()
        _ = try await launch(mac, answer: .unanswered) { services in
            let store = services.daemon.store, connection = try #require(services.daemon.connection)
            let typed = try await services.windows.createWorkspace(WorkspaceSpawn(cwd: mac.root.path, name: "typed"))
            let untouched = try await services.windows.createWorkspace(WorkspaceSpawn(cwd: mac.root.path, name: "untouched"))
            _ = try await services.daemon.appliedThroughSyncBarrier()
            let tab = try #require(store.workspace(id: typed)?.screens.flatMap(\.panes).flatMap(\.tabs).first)
            try await connection.send(tab.surface, text: "ls")
            for id in [typed, untouched] { await HalfMadeWorkspace(id, on: services.daemon).closeUnlessUsed() }
            _ = try await services.daemon.appliedThroughSyncBarrier()
            #expect(store.workspace(id: typed) != nil, "the workspace someone typed in was closed")
            #expect(store.workspace(id: untouched) == nil, "the untouched one stayed")
        }
    }

    /// What the person moved or made before the update finished stays where it is; the rest comes in below, in order.
    @Test func finishingACutOffUpdateMovesNothingThePersonPlaced() async throws {
        let mac = try mixedMac()
        _ = try await launch(mac, answer: .unanswered) { services in
            let (start, window) = try await cutOff(mac, services)
            let store = services.daemon.store
            _ = try await services.windows.createWorkspace(WorkspaceSpawn(cwd: mac.root.path, name: "mine"), into: window)
            let alpha = try #require(store.workspaces.first { $0.name == "alpha" })
            await services.sidebarDoc.placeLast(alpha, in: nil, session: store.registryID)
            await services.placementsSettled()
            let before = services.sidebarRows(window: window).filter { $0 != start }
            #expect(before.last == alpha.id && before.contains { store.workspace(id: $0)?.name == "mine" }, "fixture: \(before)")

            _ = await finish(services)
            await services.placementsSettled()
            let after = services.sidebarRows(window: window)
            #expect(Array(after.prefix(before.count)) == before, "\(before) became \(after)")
            let added = after.dropFirst(before.count).compactMap { store.workspace(id: $0)?.name }
            #expect(!added.isEmpty && added == Self.order.filter(added.contains), "\(added)")
        }
    }

    enum StartingWorkspaceUse: CaseIterable, Sendable { case typed, renamed }

    /// The starting workspace is the person's once they typed in it or named it: it stays.
    @Test(arguments: StartingWorkspaceUse.allCases)
    func aStartingWorkspaceThePersonUsedStays(_ use: StartingWorkspaceUse) async throws {
        let mac = try mixedMac()
        _ = try await launch(mac, answer: .unanswered) { services in
            let (start, _) = try await cutOff(mac, services)
            let connection = try #require(services.daemon.connection)
            let workspace = try #require(services.daemon.store.workspace(id: start))
            let tab = try #require(workspace.screens.flatMap(\.panes).flatMap(\.tabs).first)
            switch use {
            case .typed: try await connection.send(tab.surface, text: "ls")
            case .renamed: _ = try await connection.renameWorkspace(try #require(workspace.key), to: "notes", source: .user)
            }
            _ = await finish(services)
            #expect(services.daemon.store.workspace(id: start) != nil, "\(use): the workspace in use was closed")
        }
        #expect(try mac.readLedger().state == "completed")
    }
}
