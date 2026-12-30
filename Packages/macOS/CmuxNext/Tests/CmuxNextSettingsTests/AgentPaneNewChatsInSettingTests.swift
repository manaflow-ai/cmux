import Foundation
import CmuxNextSettings
import Testing

/// `agentPane.newChatsIn` (Settings > Agent Chat > Start New Chats In): where a new chat runs when
/// its composer picks nothing, this Mac by default (Leo turns Cloud on himself). It reaches the page
/// on the `composer` event (webviews composerSettings.ts, runLocationDefault.ts).
struct AgentPaneNewChatsInSettingTests {
    @Test func thisMacByDefaultAndOnThePage() {
        let snapshot = CmuxConfigSnapshot.parse(.object([:]), validDensities: [], validMetrics: [])
        #expect(snapshot.agentPaneComposer.newChatsIn == .local)
        #expect(snapshot.agentPaneComposer.pageValue.value(at: ["newChatsIn"])?.stringValue == "local")
        let row = SettingsSchema.descriptor(for: AgentPaneComposerSetting.newChatsInPath)
        #expect(row?.defaultValue == .string("local"))
        #expect(row?.section == .general)
    }

    @Test func cloudRoundTrips() {
        let root = JSONValue.object(["agentPane": .object(["newChatsIn": .string("cloud")])])
        let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
        #expect(snapshot.agentPaneComposer.newChatsIn == .cloud)
        #expect(snapshot.agentPaneComposer.pageValue.value(at: ["newChatsIn"])?.stringValue == "cloud")
        #expect(!snapshot.diagnostics.contains { $0.path == "agentPane.newChatsIn" })
    }

    /// An agent may set it when the person asks (Leo, 2026-10-31: an agent said it wasn't allowed to).
    @Test func agentsMaySetIt() {
        #expect(SettingsSchema.agentSettableKeys.contains("agentPane.newChatsIn"))
        #expect(SettingsSchema.agentRefusedKeys["agentPane.newChatsIn"] == nil)
    }

    @Test func aBadValueIsThisMacWithADiagnostic() {
        for bad: JSONValue in [.string("Cloud"), .string("vm"), .bool(true)] {
            let root = JSONValue.object(["agentPane": .object(["newChatsIn": bad])])
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            #expect(snapshot.agentPaneComposer.newChatsIn == .local)
            #expect(snapshot.diagnostics.contains { $0.path == "agentPane.newChatsIn" })
        }
    }

    @Test func autoAndPeerRoundTripWithoutDiagnostics() {
        let autoRoot = JSONValue.object(["agentPane": .object(["newChatsIn": .string("auto")])])
        let autoSnap = CmuxConfigSnapshot.parse(autoRoot, validDensities: [], validMetrics: [])
        #expect(autoSnap.agentPaneComposer.newChatsInPlacement == .auto)
        #expect(autoSnap.agentPaneComposer.newChatsIn == .local)
        #expect(autoSnap.agentPaneComposer.pageValue.value(at: ["newChatsIn"])?.stringValue == "auto")
        #expect(!autoSnap.diagnostics.contains { $0.path == "agentPane.newChatsIn" })

        let peerRoot = JSONValue.object(["agentPane": .object(["newChatsIn": .string("peer:devbox-1")])])
        let peerSnap = CmuxConfigSnapshot.parse(peerRoot, validDensities: [], validMetrics: [])
        #expect(peerSnap.agentPaneComposer.newChatsInPlacement == .peer("devbox-1"))
        #expect(peerSnap.agentPaneComposer.newChatsIn == .local)
        #expect(peerSnap.agentPaneComposer.pageValue.value(at: ["newChatsIn"])?.stringValue == "peer:devbox-1")
        #expect(!peerSnap.diagnostics.contains { $0.path == "agentPane.newChatsIn" })
    }

    @Test func malformedPeerValuesEmitDiagnosticAndFallBackToLocal() {
        for bad: JSONValue in [.string("peer:"), .string("peer:bad host"), .string("peer:../x"), .string("peer:a/b")] {
            let root = JSONValue.object(["agentPane": .object(["newChatsIn": bad])])
            let snapshot = CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
            #expect(snapshot.agentPaneComposer.newChatsIn == .local)
            #expect(snapshot.agentPaneComposer.newChatsInPlacement == .local)
            #expect(snapshot.diagnostics.contains { $0.path == "agentPane.newChatsIn" })
        }
    }

    @Test func legacyNewChatsInMutationStaysSyncedWithPageValue() {
        var setting = AgentPaneComposerSetting.fallback
        setting.newChatsIn = .cloud
        #expect(setting.newChatsInPlacement == .cloud)
        #expect(setting.pageValue.value(at: ["newChatsIn"])?.stringValue == "cloud")
        setting.newChatsIn = .local
        #expect(setting.newChatsInPlacement == .local)
        #expect(setting.pageValue.value(at: ["newChatsIn"])?.stringValue == "local")
    }

    @Test func repoPlacementHintLoadsFromSetupJsonAndStopsAtGitRoot() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("cmux-placement-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmp) }

        let repo = tmp.appendingPathComponent("repo", isDirectory: true)
        let nested = repo.appendingPathComponent("Sources/Sub", isDirectory: true)
        let cmuxDir = repo.appendingPathComponent(".cmux", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: cmuxDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true)
        try """
        {
          "schema": "cmux.setup/v1",
          "version": 1,
          "steps": [],
          "placement": {
            "prefer": "devbox",
            "localGitFetchRestricted": true
          }
        }
        """.write(to: cmuxDir.appendingPathComponent("setup.json"), atomically: true, encoding: .utf8)

        let loaded = AgentPaneComposerSetting.RepoPlacementHint.load(forDirectory: nested, home: tmp)
        #expect(loaded == AgentPaneComposerSetting.RepoPlacementHint(prefer: .devbox, localGitFetchRestricted: true))
        #expect(loaded?.prefersRemote == true)

        // Malformed JSON fails open.
        #expect(AgentPaneComposerSetting.RepoPlacementHint.parse("{broken") == nil)
        #expect(AgentPaneComposerSetting.RepoPlacementHint.parse(#"{"placement":{"prefer":"local","localGitFetchRestricted":true}}"#)?.prefersRemote == false)
    }

    @Test func turn0PlacementHonorsRepoHintAutoPeerAndOverrides() {
        let devboxHint = AgentPaneComposerSetting.RepoPlacementHint(prefer: .devbox, localGitFetchRestricted: true)

        // Brand-new folder with repo hint routes to healthy devbox peer instead of local.
        let pickedDefault = AgentPaneComposerSetting.resolveTurn0Placement(
            newChatsIn: .local,
            context: .init(
                repoHint: devboxHint,
                peers: ["down-box", "hot-box", "devbox-a", "devbox-b"],
                peerConnected: ["down-box": false, "hot-box": true, "devbox-a": true, "devbox-b": true],
                peerHealthy: ["hot-box": false, "devbox-a": true, "devbox-b": true],
                defaultMachine: "devbox-b"
            )
        )
        #expect(pickedDefault == .peer("devbox-b"))

        // Falls back to Cloud when no healthy devbox peer exists.
        let cloudFallback = AgentPaneComposerSetting.resolveTurn0Placement(
            newChatsIn: .local,
            context: .init(
                repoHint: devboxHint,
                peers: ["down-box"],
                peerConnected: ["down-box": false],
                cloudAvailable: true
            )
        )
        #expect(cloudFallback == .cloud)

        // Explicit user pick or folder history overrides repo hint.
        #expect(AgentPaneComposerSetting.resolveTurn0Placement(
            newChatsIn: .local,
            picked: .local,
            context: .init(repoHint: devboxHint, peers: ["devbox-a"])
        ) == .local)
        #expect(AgentPaneComposerSetting.resolveTurn0Placement(
            newChatsIn: .local,
            folderDefault: .local,
            context: .init(repoHint: devboxHint, peers: ["devbox-a"])
        ) == .local)

        // Settings "peer:<name>" and "auto" resolve cleanly.
        #expect(AgentPaneComposerSetting.resolveTurn0Placement(newChatsIn: .peer("devbox-b"), folderDefault: .local, picked: .local) == .peer("devbox-b"))
        #expect(AgentPaneComposerSetting.resolveTurn0Placement(newChatsIn: .auto, context: .init(peers: ["devbox-a"])) == .peer("devbox-a"))
    }
}
