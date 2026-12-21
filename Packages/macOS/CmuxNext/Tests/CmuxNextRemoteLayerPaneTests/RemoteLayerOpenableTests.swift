import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxNextSettings
import Foundation
import Testing

/// The helpers a person opens by name (Settings > Helper Apps, the palette's Open Helper…): `remoteLayer.helpers.openable`
/// lists the sample helper the app carries, then each added one, and `remoteLayer.open {helper}` starts the one it
/// names through the same admission as its path. A name that names no helper opens nothing and asks nothing.
@MainActor @Suite(.serialized)
struct RemoteLayerOpenableTests {
    static let signed = RemoteLayerHelperApprovalTests.signed

    private final class NoActions: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    /// The sources `remoteLayer.open` opened tabs with.
    private final class Opens { var sources: [RemoteLayerHelperSource?] = [] }
    /// How many cards the prompt showed.
    private final class Cards { var shown = 0 }

    /// An app bundle that carries the sample helper (`sample`), or none.
    static func appBundle(sample: Bool) throws -> URL {
        let app = FileManager.default.temporaryDirectory.appending(path: "openable-\(UUID().uuidString).app", directoryHint: .isDirectory)
        guard sample else { return app }
        let file = RemoteLayerPanes.sample(in: app)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return app
    }

    private static func router(_ panes: RemoteLayerPanes, app: URL, opens: Opens) -> ControlRouter {
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: NoActions(), configuration: .init(requestDeadline: .seconds(30)))
        router.register(RemoteLayerControlMethods.make(panes, appBundle: app, caller: { _ in nil }, open: { _, source in
            opens.sources.append(source)
            return ["tab": "t"]
        }))
        return router
    }

    @Test func theSampleIsListedFirstThenTheAddedHelpers() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        _ = try await approvals.add(RemoteLayerCode.file(Self.signed).get().signer, name: "sleep")
        let app = try Self.appBundle(sample: true)
        defer { try? FileManager.default.removeItem(at: app) }
        let router = Self.router(RemoteLayerPanes(approvals: approvals), app: app, opens: Opens())
        guard case .success(let reply) = await router.handle(ControlRequest(id: "1", method: "remoteLayer.helpers.openable")) else {
            Issue.record("openable refused")
            return
        }
        let helpers = try #require(reply["helpers"]?.arrayValue)
        #expect(helpers.count == 2)
        #expect(helpers[0]["id"] == .string(RemoteLayerPanes.sampleID))
        #expect(helpers[0]["bundled"] == .bool(true))
        #expect(helpers[0]["path"] == .string(RemoteLayerPanes.sample(in: app).path))
        #expect(helpers[1]["name"] == .string("sleep"))
        #expect(helpers[1]["bundled"] == .bool(false))
    }

    /// A build that carries no sample (a host that could not build it) lists only the added helpers.
    @Test func aBuildWithNoSampleListsOnlyTheAddedOnes() async throws {
        let app = try Self.appBundle(sample: false)
        let rows = await RemoteLayerPanes.openable(RemoteLayerHelperApprovals(storage: .memory()), appBundle: app)
        #expect(rows.isEmpty)
        #expect(await RemoteLayerPanes.source(helper: RemoteLayerPanes.sampleID, approvals: RemoteLayerHelperApprovals(storage: .memory()),
                                              appBundle: app) == nil)
    }

    @Test func anAddedHelperOpensByItsNameWithNoCard() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let added = try await approvals.add(RemoteLayerCode.file(Self.signed).get().signer, name: "sleep")
        let panes = RemoteLayerPanes(approvals: approvals)
        let cards = Cards()
        panes.prompt.present = { request in if request != nil { cards.shown += 1 } }
        let opens = Opens()
        let router = Self.router(panes, app: try Self.appBundle(sample: false), opens: opens)
        for name in [added.id, "sleep"] {
            guard case .success = await router.handle(ControlRequest(id: "1", method: "remoteLayer.open", params: ["helper": .string(name)])) else {
                Issue.record("an added helper named \(name) did not open")
                return
            }
        }
        #expect(opens.sources == [.launch(path: Self.signed, arguments: []), .launch(path: Self.signed, arguments: [])])
        #expect(cards.shown == 0)
    }

    @Test func theSampleOpensFromInsideTheAppBundle() async throws {
        let app = try Self.appBundle(sample: true)
        defer { try? FileManager.default.removeItem(at: app) }
        let source = await RemoteLayerPanes.source(helper: RemoteLayerPanes.sampleID, approvals: RemoteLayerHelperApprovals(storage: .memory()),
                                                   appBundle: app)
        #expect(source == .launch(path: RemoteLayerPanes.sample(in: app).path, arguments: []))
    }

    @Test func aNameThatNamesNoHelperOpensNothingAndAsksNothing() async throws {
        let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
        let cards = Cards()
        panes.prompt.present = { request in if request != nil { cards.shown += 1 } }
        let opens = Opens()
        let router = Self.router(panes, app: try Self.appBundle(sample: false), opens: opens)
        guard case .failure(let error) = await router.handle(ControlRequest(id: "1", method: "remoteLayer.open", params: ["helper": "nobody"])) else {
            Issue.record("a name of no helper opened a tab")
            return
        }
        #expect(error.code == "not_found")
        #expect(opens.sources.isEmpty)
        #expect(cards.shown == 0)
    }

    /// Every build carries the sample now, so a file at its path counts as cmux's own only when it is signed as the
    /// sample, by the app's own team: any other code there is a helper like any other, and the card asks.
    @Test func onlyTheSampleSignedByTheAppsTeamIsOwnCode() throws {
        var app = try RemoteLayerCode.file(Self.signed).get().signer
        app.teamID = "7WLXT3NR37"
        var sample = app
        sample.identifier = RemoteLayerOwnCode.sampleIdentifier
        #expect(RemoteLayerOwnCode.sampleSigner(sample, app: app))
        var stranger = sample
        stranger.teamID = "OTHERTEAM1"
        #expect(!RemoteLayerOwnCode.sampleSigner(stranger, app: app))
        var renamed = sample
        renamed.identifier = "com.example.other"
        #expect(!RemoteLayerOwnCode.sampleSigner(renamed, app: app))
        #expect(!RemoteLayerOwnCode.sampleSigner(sample, app: nil))
    }

    /// When cmux cannot read its own signature, a team-less file named as the sample is not cmux's own: no team on
    /// either side is not the app's team.
    @Test func withNoAppSignerATeamlessSampleIsNotOwnCode() throws {
        var sample = try RemoteLayerCode.file(Self.signed).get().signer
        sample.identifier = RemoteLayerOwnCode.sampleIdentifier
        sample.teamID = nil
        #expect(!RemoteLayerOwnCode.sampleSigner(sample, app: nil))
        var app = sample
        app.identifier = "com.cmuxterm.app"
        #expect(RemoteLayerOwnCode.sampleSigner(sample, app: app))
    }
}
