import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextAppCore
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDaemonService
@testable import CmuxNextImportCards
import CmuxNextImportSuggestions
import CmuxNextOnboarding
import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// The one-time classic migration at launch, end to end: the real daemon, the
/// app's restore, and classic's session file `session-groups.json` (two
/// windows, groups, a colored and a pinned workspace, a Cloud VM workspace;
/// see ``ClassicTestHome/groupsFixture``). Each test is one person's upgrade
/// path from classic: first launch, relaunch, downgrade and upgrade again, a
/// run cut off midway, then Import Workspaces from Classic cmux. A later
/// launch is the launch's own run again (`migrateClassic(.automatic)`) on the
/// same daemon tree, which is what a relaunch restores.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ClassicMigrationTests {
    private static let fixture = ClassicTestHome.groupsFixture

    /// What the tree holds after a run.
    private struct Tree {
        /// Workspace names (Home and the launch's New Tab page left out).
        var names: [String] = []
        /// Group name by workspace name.
        var groups: [String: String] = [:]
        var colors: [String: String] = [:]
        var pinned: Set<String> = []
        /// Group names with whether each is collapsed.
        var groupNames: [String: Bool] = [:]
        /// Workspace names per window that owns any of them (its guests, another window's, not counted).
        var windows: [[String]] = []
        var notice: String?
    }

    /// A Mac that ran classic: the daemon's home folder with classic's session file, the
    /// migration's folder the daemon keeps there, and a daemon state folder, all under one scratch folder.
    private final class Mac {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cn-migrate-\(UUID().uuidString.prefix(8))")
        var home: ClassicTestHome { ClassicTestHome(root: root) }
        var session: URL { home.session() }
        var settingsImportCalls = 0
        /// The daemon's login shell.
        var shell = "/bin/sh"
        /// The app's bundle id, which names the migration's folder (set at launch).
        var bundleID = "com.cmuxterm.app.next"
        var migration: URL { home.migration(bundleID) }
        var ledger: URL { migration.appendingPathComponent("ledger.json") }

        func readLedger() throws -> ClassicTestLedger { try ClassicTestLedger.read(migration) }

        init(edit: (inout [String: Any]) -> Void = { _ in }) throws {
            try FileManager.default.createDirectory(at: home.classic, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("proj/api/logs"), withIntermediateDirectories: true)
            for folder in ["web", "db"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("proj/\(folder)"), withIntermediateDirectories: true)
            }
            try write(edit)
        }

        /// Classic saves its session (again): `edit` changes the fixture first.
        func write(_ edit: (inout [String: Any]) -> Void) throws {
            let text = try String(contentsOf: ClassicMigrationTests.fixture, encoding: .utf8)
                .replacingOccurrences(of: "\\/", with: "/")
                .replacingOccurrences(of: "/Users/cmux/p4rt-classic/proj", with: root.appendingPathComponent("proj").path)
                .replacingOccurrences(of: "/Users/cmux", with: root.path)
            var json = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            edit(&json)
            try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: session, options: .atomic)
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    /// The first app launch on `mac`: restore and the launch's migration, then `after`.
    /// `verified: false` connects without the install key, so the daemon refuses `classic_import.*` as it refuses an
    /// app it cannot verify.
    private func launch(_ mac: Mac, state: String = "state", answer: ClassicImportAnswer = .accepted, verified: Bool = true,
                        after: @MainActor (AppServices) async throws -> Void = { _ in }) async throws -> Tree {
        let binary = try #require(SameTreeDaemonBinary.url)
        // `classic_import.*` is the verified app's only: the daemon gets an install key and the
        // connection proves it, as the app's own (`DaemonService.localConfiguration`).
        let key = FrontendInstallKey.generate()
        let launcher = DaemonLauncher(
            configuration: .init(binary: binary, session: "cn-migrate-\(UUID().uuidString.prefix(8).lowercased())",
                                 stateDirectory: mac.root.appendingPathComponent(state), installKey: key),
            environment: { [home = mac.home, shell = mac.shell] in home.daemonEnvironment(shell: shell) })
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        mac.bundleID = AppOnboardingServices(owner: services.onboarding).classicBundleID
        services.onboarding.classicMigrationAtLaunch = true
        services.onboarding.classicMigrationConfirmation = { preview in
            #expect(preview.counts == nil)
            return answer
        }
        services.onboarding.importClassicSettings = { mac.settingsImportCalls += 1 }
        services.onboarding.classicSessionsDirectory = mac.home.classic
        services.daemon.start {
            DaemonConnection(configuration: DaemonConnection.Configuration(terminalEnvironment: nil, sessionEvents: true, clientHello: .init(installKey: verified ? key : nil)),
                             endpointProvider: launcher.endpointProvider)
        }
        services.windows.restoreWhenLoaded()
        defer {
            services.daemon.shutdownConnection()
            for controller in services.windows.controllers { controller.window?.close() }
        }
        let result: Result<Tree, any Error>
        do {
            try await Self.awaitMigration(services)
            try await after(services)
            // The run queues its sidebar placements; read the tree once they have landed.
            await services.placementsSettled()
            result = .success(Self.read(services))
        } catch { result = .failure(error) }
        if let connection = services.daemon.connection {
            services.daemon.shutdownConnection()
            await connection.close()
            _ = try? await connection.shutdownDaemon(endTerminals: true)
        }
        return try result.get()
    }

    /// Waits for restore and the migration run it starts.
    private static func awaitMigration(_ services: AppServices) async throws {
        let deadline = ContinuousClock.now + .seconds(90)
        while services.onboarding.classicMigrationRun == nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let run = try #require(services.onboarding.classicMigrationRun, "launch started no classic migration")
        // A run that failed (a damaged file) is the test's to judge.
        _ = await run.result
    }

    /// A later launch's run, on the same tree.
    @discardableResult
    private static func relaunch(_ services: AppServices) async throws -> ClassicMigrationOutcome {
        try await AppOnboardingServices(owner: services.onboarding).migrateClassic(.automatic) { _ in .accepted }
    }

    private static func read(_ services: AppServices) -> Tree {
        let store = services.daemon.store
        var tree = Tree(notice: services.onboarding.classicImportNotice)
        let groups = Dictionary(store.personal.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        tree.groupNames = Dictionary(store.personal.groups.map { ($0.name, $0.collapsed) }, uniquingKeysWith: { first, _ in first })
        let mine = store.workspaces.filter { $0.kind != "home" && !$0.screens.flatMap(\.panes).isEmpty }
        for workspace in mine {
            tree.names.append(workspace.name)
            // Personal group membership lives in the home session's personal state.
            let personal = store.registryID.flatMap { session in
                workspace.key.flatMap { store.personal.workspace(session: session, key: $0.rawValue) }
            }
            if let group = (personal?.group ?? workspace.group).flatMap({ groups[$0] }) { tree.groups[workspace.name] = group.name }
            if let color = workspace.color { tree.colors[workspace.name] = color }
            if workspace.pinned { tree.pinned.insert(workspace.name) }
        }
        let byID = Dictionary(mine.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        // Each window's own workspaces: since #44275 two windows on one space list each other's as guests, so every
        // classic window, all on the default space, lists them all; which window owns each is what the import made.
        tree.windows = services.windows.registry.value.windows.map { $0.ownedIDs.compactMap { byID[$0] } }.filter { !$0.isEmpty }
        return tree
    }

    private static let classicNames = ["split api", "pinned one", "second window"]

    /// A No an earlier build kept from the launch's preview does not hold classic's save back: the launch
    /// imports without asking, so the next automatic run brings every workspace and clears the No.
    @Test func aRecordedNoDoesNotHoldTheLaunchsImportBack() async throws {
        let mac = try Mac()
        let tree = try await launch(mac, answer: .declined) { services in
            #expect(Self.read(services).names.allSatisfy { !Self.classicNames.contains($0) })
            #expect(mac.settingsImportCalls == 0)
            let declined = try mac.readLedger()
            #expect(declined.declinedAt != nil && declined.state == "completed" && declined.runs == 0, "\(declined)")
            // Declining records no session metadata derived from its contents.
            #expect(declined.source == nil && declined.workspaces.isEmpty, "\(declined.workspaces)")
            #expect(!FileManager.default.fileExists(atPath: mac.migration.appendingPathComponent("backups").path))
            let again = try await Self.relaunch(services)
            #expect(again.decision == .merge && again.opened.count >= Self.classicNames.count, "\(again)")
            #expect(mac.settingsImportCalls == 1)
            // A launch after that makes nothing again.
            let after = try await Self.relaunch(services)
            #expect(after.decision == .skip("unchanged") && after.opened.isEmpty, "\(after)")
        }
        for name in Self.classicNames { #expect(tree.names.contains(name), "\(tree.names)") }
        let imported = try mac.readLedger()
        #expect(imported.declinedAt == nil && imported.runs == 1, "\(imported)")
    }

    /// Nobody answered the launch's preview (its window closed under it): nothing comes over and no No is kept.
    /// The next launch, whose tree now holds the first launch's New Tab page, asks again instead of only
    /// recording classic's workspaces as seen.
    @Test func anUnansweredLaunchPreviewAsksAgainNextLaunch() async throws {
        let mac = try Mac()
        let tree = try await launch(mac, answer: .unanswered) { services in
            #expect(Self.read(services).names.allSatisfy { !Self.classicNames.contains($0) })
            #expect(mac.settingsImportCalls == 0)
            let first = try mac.readLedger()
            #expect(first.declinedAt == nil && first.source == nil && first.runs == 0 && first.workspaces.isEmpty, "\(first)")
            let next = try await Self.relaunch(services)
            #expect(mac.settingsImportCalls == 1)
            #expect(next.decision == .merge && next.opened.count >= Self.classicNames.count, "\(next)")
        }
        for name in Self.classicNames { #expect(tree.names.contains(name), "\(tree.names)") }
    }

    @Test func failedSettingsCanRetryWithoutDuplicatingRestoredWorkspaces() async throws {
        let mac = try Mac()
        _ = try await launch(mac, answer: .unanswered) { services in
            services.onboarding.importClassicSettings = { throw CocoaError(.fileReadNoPermission) }
            await #expect(throws: CocoaError.self) { try await Self.relaunch(services) }
            let interrupted = try mac.readLedger()
            #expect(interrupted.state == "inProgress")
            let names = Self.read(services).names
            for name in Self.classicNames { #expect(names.filter { $0 == name }.count == 1) }

            services.onboarding.importClassicSettings = { mac.settingsImportCalls += 1 }
            let retried = try await Self.relaunch(services)
            #expect(mac.settingsImportCalls == 1 && retried.opened.isEmpty)
            let completed = try mac.readLedger()
            #expect(completed.state == "completed")
            let next = try await Self.relaunch(services)
            #expect(next.opened.isEmpty && mac.settingsImportCalls == 1)
            #expect(Self.read(services).names.sorted() == names.sorted())
        }
    }

    @Test func settingsAloneAreOfferedUntilAccepted() async throws {
        let mac = try Mac()
        try FileManager.default.removeItem(at: mac.session)
        let config = mac.root.appendingPathComponent(".config/cmux/cmux.json")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: config)
        _ = try await launch(mac, answer: .unanswered) { services in
            #expect(mac.settingsImportCalls == 0)
            let accepted = try await Self.relaunch(services)
            #expect(accepted.summary.settingsOnly && accepted.opened.isEmpty)
            #expect(mac.settingsImportCalls == 1)
            _ = try await AppOnboardingServices(owner: services.onboarding).migrateClassic(.automatic) { _ in
                Issue.record("settings-only import asked again after completion")
                return .declined
            }
            #expect(mac.settingsImportCalls == 1)
        }
    }

    /// First launch after the upgrade: every classic window comes back with its
    /// workspaces, groups, colors and pin; the Cloud VM workspace and the
    /// repeated one do not; the launch's empty New Tab page gives way.
    @Test func theFirstLaunchBringsWindowsGroupsColorsAndPins() async throws {
        let mac = try Mac()
        let before = try Data(contentsOf: mac.session)
        let tree = try await launch(mac)
        for name in Self.classicNames { #expect(tree.names.contains(name), "\(tree.names)") }
        #expect(!tree.names.contains("vm box") && !tree.names.contains("duplicate of split"), "\(tree.names)")
        #expect(tree.groups["split api"] == "Backend" && tree.groups["pinned one"] == "Backend", "\(tree.groups)")
        #expect(tree.groupNames["Backend"] == true && tree.groupNames["Saved"] != nil, "\(tree.groupNames)")
        #expect(tree.colors["split api"]?.uppercased().hasPrefix("#FF6B6B") == true, "\(tree.colors)")
        #expect(tree.pinned.contains("pinned one"), "\(tree.pinned)")
        #expect(tree.windows.contains { $0.contains("second window") && !$0.contains("split api") }, "\(tree.windows)")
        #expect(tree.notice?.contains("Cloud VM") == true, "\(tree.notice ?? "no toast")")
        // The classic session file is never written; a copy is kept in the migration's folder.
        #expect(try Data(contentsOf: mac.session) == before)
        #expect(FileManager.default.fileExists(atPath: mac.migration.appendingPathComponent("backups").path))
    }

    /// The first update keeps classic's sidebar order, groups between ungrouped workspaces included.
    @Test func theFirstUpdateKeepsClassicsOrder() async throws {
        let expected = ["alpha", "in one", "beta", "in two", "gamma"]
        let mac = try Mac { json in
            guard var windows = json["windows"] as? [[String: Any]], var tabs = windows[0]["tabManager"] as? [String: Any],
                  let saved = tabs["workspaces"] as? [[String: Any]], let plain = saved.first,
                  let groups = tabs["workspaceGroups"] as? [[String: Any]], var second = groups.first else { return }
            let one = groups[0]["id"], two = "33333333-3333-4333-8333-333333333333"
            second["id"] = two
            second["name"] = "Second"
            let owner: [String: Any?] = ["in one": one, "in two": two]
            tabs["workspaceGroups"] = [groups[0], second]
            tabs["workspaces"] = expected.enumerated().map { index, name in
                var workspace = plain
                workspace["stableId"] = "BBBBBBBB-0000-4000-8000-00000000000\(index)"
                workspace["workspaceId"] = "CCCCCCCC-0000-4000-8000-00000000000\(index)"
                workspace["customTitle"] = name
                workspace["groupId"] = owner[name] ?? nil
                return workspace
            }
            tabs["selectedWorkspaceIndex"] = 0
            windows[0]["tabManager"] = tabs
            json["windows"] = [windows[0]]
        }
        let tree = try await launch(mac) { services in
            await services.placementsSettled()
            let store = services.daemon.store
            let window = try #require(services.windows.active?.state.id)
            let names = services.sidebarRows(window: window).compactMap { store.workspace(id: $0)?.name }
            #expect(names.filter(expected.contains) == expected, "\(names)")
        }
        #expect(tree.groups["in one"] == "Backend" && tree.groups["in two"] == "Second", "\(tree.groups)")
    }

    /// A person who already set NEXT up by hand (classic's workspaces never came over, so they made their own) still
    /// gets every classic workspace at the next launch, without being asked (Aziz, 2026-12-17: "we migrate their
    /// workspaces regardless"). Their own keep their place on top; classic's join the bottom of the sidebar, its pin
    /// kept, classic's selected workspace shown, and the toast says where they went. Before, the upgrade feedback of
    /// 2026-12-16 found a tree with a workspace of its own recorded classic's save as a baseline and never imported it.
    @Test func aSettledNextSetupGetsClassicsWorkspacesBelowItsOwn() async throws {
        let mac = try Mac()
        var own: [String] = []
        var shownAfter: String?
        var order: [String] = []
        var ids: [String: String] = [:]
        let tree = try await launch(mac, answer: .unanswered) { services in
            // Two workspaces of the person's own, and a tree the migration never saw (no ledger), as on a 2.0 Mac.
            let window = services.windows.active?.state.id
            for name in ["mine one", "mine two"] {
                own.append(try await services.windows.createWorkspace(WorkspaceSpawn(cwd: mac.root.path, name: name), into: window))
            }
            try FileManager.default.removeItem(at: mac.ledger)
            let first = try await AppOnboardingServices(owner: services.onboarding).migrateClassic(.automatic, firstWorkspace: nil) { _ in .accepted }
            #expect(first.decision != .skip("in_use_before") && first.opened.count >= Self.classicNames.count, "\(first)")
            #expect(services.onboarding.classicImportNotice?.hasPrefix(ClassicImportStrings.importedBelow) == true,
                    "\(services.onboarding.classicImportNotice ?? "no toast")")
            let again = try await Self.relaunch(services)
            #expect(again.opened.isEmpty, "\(again)")
            await services.placementsSettled()
            // Their own window, by id: with no window ordered in, `active` is the one made last, classic's second.
            let mine = window.flatMap { services.windows.states[$0] }
            shownAfter = mine?.workspaceID
            ids = Dictionary(services.daemon.store.workspaces.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first })
            if let mine { order = services.sidebarRows(window: mine.id) }
        }
        for name in Self.classicNames + ["mine one", "mine two"] { #expect(tree.names.filter { $0 == name }.count == 1, "\(tree.names)") }
        #expect(tree.pinned.contains("pinned one") && tree.groups["split api"] == "Backend", "\(tree.pinned) \(tree.groups)")
        let imported = order.filter { !own.contains($0) }
        let lastOwn = own.compactMap { order.firstIndex(of: $0) }.max()
        #expect(lastOwn != nil && !imported.isEmpty && imported.allSatisfy { order.firstIndex(of: $0)! > lastOwn! },
                "the person's own workspaces are not all above classic's: \(order) own \(own)")
        #expect(shownAfter != nil && shownAfter == ids["split api"], "classic's selected workspace is not shown: \(String(describing: shownAfter))")
    }

    /// Relaunching makes nothing again, and Import Workspaces from Classic
    /// cmux says what stayed in classic instead of duplicating the rest.
    @Test func aRelaunchAndTheActionMakeNoDuplicates() async throws {
        let mac = try Mac()
        var first: [String] = []
        let tree = try await launch(mac) { services in
            first = Self.read(services).names
            let again = try await Self.relaunch(services)
            #expect(again.decision == .skip("unchanged") && again.opened.isEmpty, "\(again)")
            var ran = false
            let work = services.registry.capturingWork { ran = services.registry.perform("workspace.importClassic") }
            #expect(ran)
            for task in work { #expect(await task.value == nil) }
        }
        // Classic's workspaces, each once (the launch's empty New Tab page may close meanwhile).
        let classic = { (names: [String]) in names.filter(Self.classicNames.contains).sorted() }
        #expect(classic(tree.names) == classic(first) && classic(first) == Self.classicNames.sorted(), "\(first) then \(tree.names)")
        // The Cloud VM workspace still stays in classic, so the toast says that, not that every workspace is here (#87544).
        #expect(tree.notice == ClassicImportStrings.cloudVMsStay, "\(tree.notice ?? "no toast")")
    }

    /// What the cmux Classic card's runs reported.
    @MainActor private final class CardRuns {
        var progress: [Double] = []
        var opened: [Int?] = []
        var statuses: [String?] = []
    }

    /// The cmux Classic card in Settings › Import runs the action's own import as a tracked job:
    /// progress that moves with each classic workspace, then "Imported N sessions". Run again,
    /// the migration ledger opens nothing twice and the card says "Done" (a run that opens no
    /// workspace reads "Done", not "Imported 0 sessions": ImportCardDeck.doneStatus, #53730).
    @Test func theClassicCardImportsAsAJobAndASecondRunOpensNothing() async throws {
        let mac = try Mac()
        let runs = CardRuns()
        let tree = try await launch(mac, answer: .unanswered) { services in
            services.onboarding.classicMigrationConfirmation = { _ in .accepted }
            let defaults = try #require(UserDefaults(testSuiteName: "cn-migrate-cards-\(UUID().uuidString)"))
            let center = ImportSuggestionsCenter(defaults: defaults, ledgerURL: mac.root.appendingPathComponent("import-jobs.json"))
            center.scanThisMac = { _ in [ImportFinding(id: "cmux.classic", kind: .cmuxClassic, name: "cmux Classic", count: 3)] }
            var host = OnboardingHandlers.importCardsHost(services)
            let shared = host.importClassic
            host.importClassic = { report in
                let opened = try await shared { fraction in
                    runs.progress.append(fraction)
                    report(fraction)
                }
                runs.opened.append(opened)
                return opened
            }
            center.host = host
            await withCheckedContinuation { done in center.scan { done.resume() } }
            for _ in 0..<2 {
                try center.perform("cmux.classic", .start)
                await center.settled("cmux.classic")
                runs.statuses.append(center.list().cards.first { $0.id == "cmux.classic" }?.status)
            }
        }
        let first = try #require(runs.opened.first ?? nil)
        #expect(first >= 3 && runs.opened.count == 2 && runs.opened.last == 0, "\(runs.opened)")
        #expect(runs.statuses == ["Imported \(first) sessions", "Done"], "\(runs.statuses)")
        // Progress moved up as each workspace was handled, to the whole run.
        #expect(runs.progress.count >= first && runs.progress == runs.progress.sorted() && runs.progress.last == 1, "\(runs.progress)")
        let classic = tree.names.filter(Self.classicNames.contains).sorted()
        #expect(classic == Self.classicNames.sorted(), "\(tree.names)")
    }

    /// Downgrade to classic, which makes a workspace in the Backend group and
    /// renames one that already came over, then upgrade again: the launch imports
    /// once per install (#86353), so it brings nothing, and Import Workspaces from Classic cmux
    /// brings only the new workspace, into the same group; the rename is not merged.
    @Test func aReUpgradeMergesOnlyWhatClassicMadeMeanwhile() async throws {
        let mac = try Mac()
        let tree = try await launch(mac) { services in
            // The first launch brought everything: a workspace it left half made comes over again in the merge.
            let first = try await #require(services.onboarding.classicMigrationRun).value
            #expect(first.failures.isEmpty, "\(first.failures)")
            try mac.write { root in
                root["createdAt"] = 1_891_728_605.0
                var windows = root["windows"] as? [[String: Any]] ?? []
                var manager = windows[0]["tabManager"] as? [String: Any] ?? [:]
                var workspaces = manager["workspaces"] as? [[String: Any]] ?? []
                var added = workspaces[0]
                added["stableId"] = "AAAAAAAA-0000-4000-8000-000000000099"
                added["customTitle"] = "made while downgraded"
                added["customTitleSource"] = "user"
                added["groupId"] = ClassicTestHome.backendGroup
                workspaces[1]["customTitle"] = "renamed in classic"
                workspaces.append(added)
                manager["workspaces"] = workspaces
                windows[0]["tabManager"] = manager
                root["windows"] = windows
            }
            let launch = try await Self.relaunch(services)
            #expect(launch.decision == .skip("already_migrated") && launch.opened.isEmpty, "\(launch)")
            let merge = try await AppOnboardingServices(owner: services.onboarding).migrateClassic(.manual) { _ in .accepted }
            #expect(merge.opened.count == 1, "\(merge)")
            // The new workspace's group lands with the daemon's next events, after the run returns.
            let deadline = ContinuousClock.now + .seconds(5)
            while Self.read(services).groups["made while downgraded"] == nil, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
            // The person typed that name: it is pinned, so no tab title takes its place.
            let named = services.daemon.store.workspaces.first { $0.name == "made while downgraded" }
            #expect(named?.nameSource == .user)
        }
        #expect(tree.names.filter { $0 == "made while downgraded" }.count == 1, "\(tree.names)")
        #expect(tree.names.filter { $0 == "split api" }.count == 1 && !tree.names.contains("renamed in classic"), "\(tree.names)")
        #expect(tree.groups["made while downgraded"] == "Backend", "\(tree.groups)")
        #expect(tree.groups.values.filter { $0 == "Backend" }.count == 3, "\(tree.groups)")
    }

    /// The app quit while "pinned one" was half made: the next launch closes
    /// the half-made workspace and makes it once.
    @Test func aRunCutOffMidwayResumesWithoutDuplicates() async throws {
        let mac = try Mac()
        let key = ClassicTestHome.pinnedKey
        let tree = try await launch(mac) { services in
            var ledger = try mac.readLedger()
            ledger.state = "inProgress"
            ledger.workspaces[key]?.stage = "created"
            try ledger.write(mac.migration)
            let resume = try await Self.relaunch(services)
            #expect(resume.decision == .resume && resume.opened.count == 1, "\(resume)")
        }
        #expect(tree.names.filter { $0 == "pinned one" }.count == 1, "\(tree.names)")
        let resumed = try mac.readLedger()
        #expect(resumed.state == "completed" && resumed.workspaces[key]?.stage == "done" && resumed.runs == 2)
    }

    /// A half-made workspace the person has started something in since is never closed: the next launch makes the
    /// workspace again beside it.
    @Test func aHalfMadeWorkspaceSomeoneWorksInIsNotClosed() async throws {
        let mac = try Mac()
        let key = ClassicTestHome.pinnedKey
        _ = try await launch(mac) { services in
            var ledger = try mac.readLedger()
            let half = try #require(ledger.workspaces[key]?.nextWorkspace)
            ledger.state = "inProgress"
            ledger.workspaces[key]?.stage = "created"
            try ledger.write(mac.migration)
            let store = services.daemon.store
            let tab = try #require(store.workspace(id: half)?.screens.flatMap(\.panes).flatMap(\.tabs).first)
            // Reported right before the run: its cleanup must not read the store before this shows there.
            _ = try await #require(services.daemon.connection).request(ReportAgentRequest(surface: tab.surface, state: .idle))
            let resume = try await Self.relaunch(services)
            #expect(resume.decision == .resume && resume.opened.count == 1 && resume.opened != [half], "\(resume)")
            #expect(store.workspace(id: half) != nil, "the workspace in use was closed")
        }
        let ledger = try mac.readLedger()
        #expect(ledger.state == "completed" && ledger.workspaces[key]?.stage == "done", "\(ledger)")
    }

    /// What a failed import and the next run's cleanup close: only a workspace nothing runs in, by the daemon's state
    /// at that moment. An agent the store does not show yet keeps its workspace, and so does a store that cannot catch up.
    @Test func aHalfMadeWorkspaceClosesOnlyWhenTheDaemonShowsItUnused() async throws {
        let mac = try Mac()
        _ = try await launch(mac) { services in
            let daemon = services.daemon, store = daemon.store
            let connection = try #require(daemon.connection)
            let made = try #require(try mac.readLedger().workspaces[ClassicTestHome.pinnedKey]?.nextWorkspace)
            let half = HalfMadeWorkspace(made, on: daemon)
            let tab = try #require(store.workspace(id: made)?.screens.flatMap(\.panes).flatMap(\.tabs).first)
            _ = try await daemon.appliedThroughSyncBarrier()

            // The store cannot catch up: the unused workspace stays.
            store.eventHold = { _ in true }
            _ = try await connection.request(ReportAgentRequest(surface: tab.surface, state: .idle))
            #expect(!tab.runsCommandOrAgent, "fixture: the report is not late")
            await half.closeUnlessUsed()
            #expect(!tab.runsCommandOrAgent, "fixture: the store caught up while held")

            // The report arrives while the close waits: the workspace is in use.
            let close = Task { await half.closeUnlessUsed() }
            try await Task.sleep(for: .milliseconds(300))
            store.releaseHeldEvents()
            await close.value
            _ = try await daemon.appliedThroughSyncBarrier()
            #expect(tab.runsCommandOrAgent && store.workspace(id: made) != nil, "the workspace in use was closed")

            // The agent ended: nothing runs there.
            _ = try await connection.request(ReportAgentRequest(surface: tab.surface, state: .done))
            await half.closeUnlessUsed()
            _ = try await daemon.appliedThroughSyncBarrier()
            #expect(store.workspace(id: made) == nil, "the unused workspace stayed open")
        }
    }

    /// A terminal whose shell ends at once (a broken login file) costs its own tab, never the workspace: the import
    /// used to fail on the changed layout and leave the workspace half made, and the next launch closed it, ending
    /// whatever the person had started in it since.
    @Test func aTerminalThatExitsWhileImportingLeavesNothingForTheNextLaunchToClose() async throws {
        let mac = try Mac()
        let shell = mac.root.appendingPathComponent("shell")
        try Data("#!/bin/sh\ncase \"$PWD\" in */proj/api/logs) exit 0;; esac\nexec /bin/sh \"$@\"\n".utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        mac.shell = shell.path
        let tree = try await launch(mac) { services in
            // The workspaces the run made, by its ledger. The store may still list the launch's empty New Tab page,
            // which the run closes at its end and whose close reaches the store with the daemon's next events.
            let imported = Set(try mac.readLedger().workspaces.values.compactMap(\.nextWorkspace))
            #expect(imported.count >= Self.classicNames.count, "\(imported)")
            let again = try await Self.relaunch(services)
            #expect(again.opened.isEmpty && again.decision != .resume, "\(again)")
            // A close by the relaunch would reach the store the same way: read it once it has caught up.
            await services.placementsSettled()
            let open = Set(services.daemon.store.workspaces.map(\.id))
            #expect(imported.isSubset(of: open), "closed: \(imported.subtracting(open))")
        }
        #expect(tree.names.contains("split api"), "\(tree.names)")
        let ledger = try mac.readLedger()
        #expect(ledger.state == "completed" && !ledger.workspaces.values.contains { $0.stage == "created" }, "\(ledger)")
    }

    /// The launch's import failing (here the daemon refuses an app it cannot verify, as it refused an ad-hoc signed
    /// upgrade) says so with Import Again when classic left a session, where before only the log knew and the person
    /// met an empty window; a Mac with no classic session hears nothing.
    @Test func aFailedLaunchImportSaysSoOnlyWhenClassicLeftASession() async throws {
        for saved in [true, false] {
            let mac = try Mac()
            if !saved { try FileManager.default.removeItem(at: mac.session) }
            let tree = try await launch(mac, verified: false) { services in
                // The run fails at its first daemon call; the session check after it reads the folder off the main thread.
                let deadline = ContinuousClock.now + .seconds(saved ? 10 : 2)
                while services.onboarding.classicImportNotice == nil, ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            #expect(tree.notice == (saved ? ClassicImportStrings.failed : nil), "saved=\(saved): \(String(describing: tree.notice))")
            #expect(tree.names.allSatisfy { !Self.classicNames.contains($0) }, "\(tree.names)")
        }
    }

    /// A damaged session file migrates nothing and breaks no launch; once
    /// classic saves a good one, the next launch migrates it.
    @Test func aDamagedSessionFileIsLeftAndRetriedOnceClassicSavesAgain() async throws {
        let mac = try Mac()
        try Data("{\"windows\": [".utf8).write(to: mac.session)
        let tree = try await launch(mac) { services in
            let broken = Self.read(services).names
            #expect(broken.allSatisfy { !Self.classicNames.contains($0) }, "\(broken)")
            try mac.write { _ in }
            let merge = try await Self.relaunch(services)
            #expect(merge.decision == .merge, "\(merge)")
        }
        for name in Self.classicNames { #expect(tree.names.contains(name), "\(tree.names)") }
    }
}
