import AppKit
import CmuxNextActions
import CmuxNextCloud
import CmuxNextCollab
import CmuxNextDesign
import CmuxNextPalette
import CmuxNextSettings
import CmuxNextSidebar
import Foundation
import Testing

@MainActor
@Suite("Teams & Channels Cmd-Shift-P Option Picker & Variants")
struct CollabPalettePickerTests {
    private nonisolated struct LocalJSONSettingsWriter: SettingsFileWriter {
        func edit(_ edits: [SettingsFileEdit], file: URL) async throws -> [Int] {
            let target = file.resolvingSymlinksInPath()
            let before = (try? String(contentsOf: target, encoding: .utf8)) ?? ""
            let original = before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? JSONValue.object([:])
                : try JSONC.parse(before)
            var root = original
            var applied: [Int] = []
            for (index, edit) in edits.enumerated() {
                switch edit {
                case let .set(path, value):
                    root = Self.setting(value, at: path[...], in: root)
                case let .setUnset(path, value):
                    guard root.value(at: path) == nil else { continue }
                    root = Self.setting(value, at: path[...], in: root)
                case let .reset(path):
                    root = Self.removing(path[...], in: root, pruning: false)
                case let .resetUnchanged(path, value):
                    guard root.value(at: path) == value else { continue }
                    root = Self.removing(path[...], in: root, pruning: true)
                }
                applied.append(index)
            }
            if root != original {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data((root.prettyText() + "\n").utf8).write(to: target, options: .atomic)
            }
            return applied
        }

        private static func setting(_ value: JSONValue, at path: ArraySlice<String>, in node: JSONValue) -> JSONValue {
            guard let key = path.first else { return value }
            var members: [String: JSONValue] = [:]
            if case let .object(existing) = node { members = existing }
            members[key] = setting(value, at: path.dropFirst(), in: members[key] ?? .object([:]))
            return .object(members)
        }

        private static func removing(_ path: ArraySlice<String>, in node: JSONValue, pruning: Bool) -> JSONValue {
            guard let key = path.first, case var .object(members) = node, let child = members[key] else { return node }
            if path.count == 1 {
                members[key] = nil
            } else {
                let pruned = removing(path.dropFirst(), in: child, pruning: pruning)
                if pruning, pruned == .object([:]) { members.removeValue(forKey: key) } else { members[key] = pruned }
            }
            return .object(members)
        }
    }

    private func makeTempConfigURL(initialJSON: String? = nil) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-collab-picker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("cmux-next.json")
        if let initialJSON {
            try Data(initialJSON.utf8).write(to: file, options: .atomic)
        }
        return file
    }

    private func makeSettings(fileURL: URL) async -> SettingsController {
        let settings = SettingsController(
            writer: LocalJSONSettingsWriter(),
            registry: ActionRegistry(),
            fileURL: fileURL,
            managedReader: FixedManagedPreferenceReader(.empty),
            managedWatchFiles: []
        )
        await settings.reload()
        return settings
    }

    private func makeHost(
        settings: SettingsController,
        onLeavePage: @escaping @MainActor () -> Void = {}
    ) -> CollabHost {
        CollabHost(
            registry: ActionRegistry(),
            callbacks: CollabHostCallbacks(
                settings: { settings },
                cloudAuth: { CloudAuth(configuration: .unavailable) },
                cloudAPIBaseURL: { nil },
                workspaceCandidates: {
                    [CollabWorkspaceCandidate(id: "local_ws_private", machineID: "local", locality: .local, title: "Local Notes")]
                },
                showPersonalWorkspace: { _ in },
                revealRemoteWorkspace: { _ in false },
                showCollabPage: {},
                leaveTopPage: onLeavePage
            )
        )
    }

    private func makeSeededState(variant: CollabSidebarVariant) -> CollabState {
        let now = Date()
        var state = CollabState(isEnabled: variant.isEnabled, sidebarVariant: variant)
        state.teams = [CollabTeam(id: "team_1", name: "Manaflow Core", unreadCount: 3)]
        state.selectedTeamID = "team_1"
        let ws = CollabSharedWorkspace(
            id: "remote_ws_01",
            remoteWorkspaceID: "remote_ws_01",
            displayName: "cmux-platform",
            role: .owner,
            memberEpoch: 1,
            createdAt: now
        )
        state.sharedWorkspaces = [ws]
        state.selectedWorkspaceID = ws.id
        let channel = CollabChannel(
            id: "chan_platform",
            workspaceID: ws.id,
            name: "platform",
            kind: .project,
            linkedWorkspaceIDs: [ws.id],
            threads: [CollabThreadSummary(id: "thr_1", channelID: "chan_platform", title: "Worker migration", replyCount: 3, unreadCount: 1)],
            latestSeq: 5,
            unreadCount: 2
        )
        state.channelsByWorkspace[ws.id] = [channel]
        state.selectedChannelID = channel.id
        let key = CollabChannelKey(workspaceID: ws.id, channelID: channel.id)
        state.expandedChannelKeys.insert(key)
        state.presenceByChannel[key] = [
            CollabPresenceMember(id: "user_a", displayName: "Alice", state: .online, workspaceID: ws.id),
            CollabPresenceMember(id: "user_b", displayName: "Bob", state: .online, threadID: "thr_1", workspaceID: ws.id),
        ]
        return state
    }

    @Test("Clean defaults are Off with zero sidebar/Dock effects, yet searchable in Cmd-Shift-P with radio submenu and Escape cancel")
    func cleanDefaultsSearchSubmenuRadioAndEscapeCancel() async throws {
        let fileURL = try makeTempConfigURL()
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let settings = await makeSettings(fileURL: fileURL)
        let host = makeHost(settings: settings)

        // 1. Clean default state is strictly Off with zero visual/sidebar/Dock side effects.
        #expect(host.persistedVariant == .off)
        #expect(host.activeVariant == .off)
        #expect(host.isEnabled == false)
        #expect(host.dockUnreadCount == 0)
        #expect(host.sidebarItemInfos().isEmpty)
        let baselineSections = [SidebarSection(kind: .pinned, isCollapsed: false, nodes: [])]
        #expect(host.prependSidebarSections(to: baselineSections) == baselineSections)

        let header = CollabSidebarTeamHeaderView()
        header.update(state: host.store.state)
        #expect(header.isHidden == true)
        #expect(header.fittingSize.height == 0)

        // 2. Native Cmd-Shift-P PaletteModel finds "Teams & Channels…" even while Off.
        let model = PaletteModel()
        let rootPage = PalettePageSpec(
            id: "root",
            title: "Commands",
            placeholder: "Search…",
            providers: [host.makePaletteProvider()],
            scope: .root
        )
        model.reset(to: rootPage)
        await model.settle()
        // Off by default does not clutter empty root.
        #expect(model.rows.isEmpty)

        model.query = "teams"
        await model.settle()
        let rootRow = try #require(model.rows.first(where: { $0.item.id == "collab:teamsAndChannels" }))
        #expect(rootRow.item.title == "Teams & Channels…")
        #expect(rootRow.item.accessory == "Off")

        // 3. Pressing Return pushes native submenu with Off (default) + integrated sidebar variants only and radio indicator.
        model.handle(.submit)
        await model.settle()
        #expect(model.currentPageID == "collab:teamsAndChannels.variants")
        let optionIDs = model.rows.map(\.item.id)
        #expect(optionIDs == ["option:off", "option:integrated", "option:compact", "option:quiet"])
        #expect(model.selectedRowID == "option:off")

        let offRow = try #require(model.rows.first { $0.item.id == "option:off" })
        #expect(offRow.item.symbol == "circle.inset.filled")
        #expect(offRow.item.accessory == "✓")
        for inactiveID in ["option:integrated", "option:compact", "option:quiet"] {
            let row = try #require(model.rows.first { $0.item.id == inactiveID })
            #expect(row.item.symbol == "circle")
            #expect(row.item.accessory == nil)
        }

        // 4. Moving highlight down while Off and pressing Escape cancels cleanly with zero writes and zero side effects.
        model.handle(.moveDown)
        #expect(model.selectedRowID == "option:integrated")
        #expect(host.isEnabled == false)
        #expect(host.activeVariant == .off)

        model.handle(.escape)
        await model.settle()
        #expect(model.currentPageID == "root")
        #expect(host.persistedVariant == .off)
        #expect(host.activeVariant == .off)
        #expect(host.isEnabled == false)
        #expect(FileManager.default.fileExists(atPath: fileURL.path) == false)
    }

    @Test("Switching integrated sidebar variants, live preview + Escape revert, persistence across restart, preserving explicit data, and reset to Off")
    func switchingVariantsPersistenceRelaunchAndResetToOff() async throws {
        // Pre-populate cmux-next.json with explicit unrelated settings and an explicit labs.teamsCollabURL.
        let initialJSON = """
        {
          "appearance": {
            "theme": "3024 Day"
          },
          "labs": {
            "teamsCollabURL": "https://collab.example.test"
          }
        }
        """
        let fileURL = try makeTempConfigURL(initialJSON: initialJSON)
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let settings1 = await makeSettings(fileURL: fileURL)
        var leavePageCount = 0
        let host1 = makeHost(settings: settings1, onLeavePage: { leavePageCount += 1 })

        // Starts Off cleanly even when teamsCollabURL is already configured.
        #expect(host1.persistedVariant == .off)
        #expect(host1.isEnabled == false)

        // Switch to Integrated Sidebar via commitVariant (same path as palette Return/click).
        await host1.commitVariant(.integrated)
        host1.store.applyPreviewState(makeSeededState(variant: .integrated))
        #expect(host1.persistedVariant == .integrated)
        #expect(host1.isEnabled == true)
        #expect(host1.dockUnreadCount == 3)

        let integratedProj = CollabSidebarProjection.project(state: host1.store.state)
        let integratedGroup = integratedProj.sections.first?.nodes.compactMap { node -> SidebarGroup? in
            if case let .group(g) = node { return g } else { return nil }
        }.first
        #expect(integratedGroup?.presence.isEmpty == false)
        #expect(integratedGroup?.explicitUnreadCount == 3)
        let header = CollabSidebarTeamHeaderView()
        header.update(state: host1.store.state)
        #expect(header.isHidden == false)
        #expect(header.fittingSize.height == 32)

        // Open Cmd-Shift-P submenu while Integrated, highlight Compact (live preview), then press Escape -> reverts cleanly!
        let model = PaletteModel()
        model.reset(to: CollabPaletteProvider.variantsPage(
            current: host1.persistedVariant,
            onPreview: { host1.setPreviewVariant($0) },
            onSelect: { host1.selectVariant($0) }
        ))
        await model.settle()
        #expect(model.selectedRowID == "option:integrated")
        let integratedOption = try #require(model.rows.first { $0.item.id == "option:integrated" })
        #expect(integratedOption.item.symbol == "circle.inset.filled")

        model.handle(.moveDown) // highlights Compact Sidebar
        #expect(model.selectedRowID == "option:compact")
        #expect(host1.activeVariant == .compact)
        #expect(host1.persistedVariant == .integrated)

        model.handle(.escape)
        await model.settle()
        #expect(host1.activeVariant == .integrated)
        #expect(host1.persistedVariant == .integrated)

        // Verify mouse-click activation (`PaletteModel.activate(rowID:)`) selects Compact Sidebar cleanly.
        var mouseChosen: CollabSidebarVariant?
        let mouseModel = PaletteModel()
        mouseModel.reset(to: PalettePageSpec(
            id: "root",
            title: "Commands",
            placeholder: "Search…",
            providers: [CollabPaletteProvider(
                currentVariant: { host1.persistedVariant },
                onPreview: { host1.setPreviewVariant($0) },
                onSelect: { mouseChosen = $0 }
            )],
            scope: .root
        ))
        mouseModel.query = "teams"
        await mouseModel.settle()
        mouseModel.activate(rowID: "collab:teamsAndChannels")
        await mouseModel.settle()
        #expect(mouseModel.currentPageID == "collab:teamsAndChannels.variants")
        mouseModel.activate(rowID: "option:compact")
        #expect(mouseChosen == .compact)

        // Switch to Compact Sidebar and verify tighter header + suppressed presence dots + preserved unread badges.
        await host1.commitVariant(.compact)
        host1.store.setSidebarVariant(.compact)
        #expect(host1.persistedVariant == .compact)
        header.update(state: host1.store.state)
        #expect(header.fittingSize.height == 28)
        let compactProj = CollabSidebarProjection.project(state: host1.store.state)
        let compactGroup = compactProj.sections.first?.nodes.compactMap { node -> SidebarGroup? in
            if case let .group(g) = node { return g } else { return nil }
        }.first
        #expect(compactGroup?.presence.isEmpty == true)
        #expect(compactGroup?.explicitUnreadCount == 3)
        #expect(host1.dockUnreadCount == 3)

        // Switch to Quiet Channels and verify presence dots, unread badges, and Dock unread count are suppressed.
        await host1.commitVariant(.quiet)
        host1.store.setSidebarVariant(.quiet)
        #expect(host1.persistedVariant == .quiet)
        let quietProj = CollabSidebarProjection.project(state: host1.store.state)
        let quietGroup = quietProj.sections.first?.nodes.compactMap { node -> SidebarGroup? in
            if case let .group(g) = node { return g } else { return nil }
        }.first
        #expect(quietGroup?.presence.isEmpty == true)
        #expect(quietGroup?.explicitUnreadCount == nil)
        #expect(host1.dockUnreadCount == 0)

        // Simulated relaunch: fresh SettingsController + fresh CollabHost reading the persisted cmux-next.json.
        let settings2 = await makeSettings(fileURL: fileURL)
        let host2 = makeHost(settings: settings2)
        #expect(host2.persistedVariant == .quiet)
        #expect(host2.isEnabled == true)
        // Explicit unrelated settings and labs.teamsCollabURL are preserved untouched!
        #expect(settings2.snapshot.root.value(at: ["appearance", "theme"])?.stringValue == "3024 Day")
        #expect(settings2.snapshot.root.value(at: CmuxConfigSnapshot.teamsCollabURLPath)?.stringValue == "https://collab.example.test")

        // Reset to Off via picker path -> zero sidebar/Dock effects, leaves collab page, persists Off across restart!
        await host1.commitVariant(.off)
        #expect(host1.persistedVariant == .off)
        #expect(host1.isEnabled == false)
        #expect(host1.dockUnreadCount == 0)
        #expect(host1.sidebarItemInfos().isEmpty)
        #expect(leavePageCount >= 1)
        header.update(state: host1.store.state)
        #expect(header.isHidden == true)
        #expect(header.fittingSize.height == 0)

        let settings3 = await makeSettings(fileURL: fileURL)
        let host3 = makeHost(settings: settings3)
        #expect(host3.persistedVariant == .off)
        #expect(host3.isEnabled == false)
        #expect(settings3.snapshot.root.value(at: CmuxConfigSnapshot.teamsCollabURLPath)?.stringValue == "https://collab.example.test")
        #expect(settings3.snapshot.root.value(at: ["appearance", "theme"])?.stringValue == "3024 Day")
    }

    @Test("Preserves legacy explicit labs.teamsCollab = true opt-in as Integrated Sidebar and honors explicit false")
    func preservesLegacyExplicitOptIn() async throws {
        #expect(CollabSidebarVariant.resolve(explicitEnabled: nil, explicitStyle: nil) == .off)
        #expect(CollabSidebarVariant.resolve(explicitEnabled: false, explicitStyle: nil) == .off)
        #expect(CollabSidebarVariant.resolve(explicitEnabled: true, explicitStyle: nil) == .integrated)
        #expect(CollabSidebarVariant.resolve(explicitEnabled: nil, explicitStyle: "compact") == .compact)
        #expect(CollabSidebarVariant.resolve(explicitEnabled: true, explicitStyle: "quiet") == .quiet)
        #expect(CollabSidebarVariant.resolve(explicitEnabled: false, explicitStyle: "compact") == .compact)
        #expect(CollabSidebarVariant.resolve(explicitEnabled: true, explicitStyle: "off") == .off)

        let legacyJSON = """
        {
          "labs": {
            "teamsCollab": true
          }
        }
        """
        let fileURL = try makeTempConfigURL(initialJSON: legacyJSON)
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let settings = await makeSettings(fileURL: fileURL)
        let host = makeHost(settings: settings)
        #expect(host.persistedVariant == .integrated)
        #expect(host.isEnabled == true)
    }
}
