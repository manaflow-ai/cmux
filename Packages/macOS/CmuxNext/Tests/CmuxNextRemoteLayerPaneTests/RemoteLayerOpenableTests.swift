import CmuxNextCompat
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

    private static func router(_ panes: RemoteLayerPanes, app: URL, opens: Opens, folder: URL? = nil) -> ControlRouter {
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: NoActions(), configuration: .init(requestDeadline: .seconds(30)))
        router.register(RemoteLayerControlMethods.make(panes, appBundle: app, helpersFolder: folder, caller: { _ in nil }, open: { _, source in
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

    /// A helpers folder holding `Clock` (a signed executable), `Notes.app` (a bundle around one), `Kit/` (a folder
    /// holding one), and what is not a helper: a hidden file, a plain text file, an empty folder.
    static func helpersFolder() throws -> URL {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appending(path: "helpers-\(UUID().uuidString)", directoryHint: .isDirectory)
        let macOS = folder.appending(path: "Notes.app/Contents/MacOS")
        try files.createDirectory(at: macOS, withIntermediateDirectories: true)
        try files.copyItem(atPath: signed, toPath: folder.appending(path: "Clock").path)
        try files.copyItem(atPath: signed, toPath: macOS.appending(path: "Notes").path)
        let plist: [String: Any] = ["CFBundleExecutable": "Notes", "CFBundleIdentifier": "dev.example.notes", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: folder.appending(path: "Notes.app/Contents/Info.plist"))
        try files.createDirectory(at: folder.appending(path: "Kit"), withIntermediateDirectories: true)
        try files.copyItem(atPath: signed, toPath: folder.appending(path: "Kit/kit-helper").path)
        try files.createDirectory(at: folder.appending(path: "Empty"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appending(path: "README.txt"))
        try files.copyItem(atPath: signed, toPath: folder.appending(path: ".hidden").path)
        return folder
    }

    @Test func theHelpersFolderListsEachHelperInItAfterTheAddedOnes() async throws {
        let folder = try Self.helpersFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = await RemoteLayerPanes.openable(RemoteLayerHelperApprovals(storage: .memory()), appBundle: try Self.appBundle(sample: false),
                                                   helpersFolder: folder)
        #expect(rows.map { $0["id"] as? String } == ["folder:Clock", "folder:Kit", "folder:Notes.app"])
        #expect(rows.map { $0["name"] as? String } == ["Clock", "Kit", "Notes"])
        #expect(rows[2]["path"] as? String == folder.appending(path: "Notes.app/Contents/MacOS/Notes").path)
        #expect(rows.allSatisfy { $0["inFolder"] as? Bool == true && $0["bundled"] as? Bool == false })
        // No folder yet: nothing listed, and listing makes none.
        let missing = folder.appending(path: "none")
        #expect(RemoteLayerPanes.inFolder(missing).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    /// Being in the folder grants nothing: opening one by name asks on the card as its path would, and a decline
    /// opens nothing.
    @Test func aFolderHelperOpensOnlyAfterThePersonAddsItOnTheCard() async throws {
        let folder = try Self.helpersFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (answer, opened) in [(RemoteLayerApprovalAnswer.declined, false), (.added, true)] {
            let panes = RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory()))
            let card = RemoteLayerControlMethodsTests.Card(panes, answer: answer)
            let opens = Opens()
            let router = Self.router(panes, app: try Self.appBundle(sample: false), opens: opens, folder: folder)
            let result = await router.handle(ControlRequest(id: "1", method: "remoteLayer.open", params: ["helper": "Kit"]))
            #expect(card.shown.count == 1)
            if opened {
                guard case .success = result else { Issue.record("an added folder helper did not open"); return }
                #expect(opens.sources == [.launch(path: folder.appending(path: "Kit/kit-helper").path, arguments: [])])
            } else {
                guard case .failure = result else { Issue.record("a declined folder helper opened"); return }
                #expect(opens.sources.isEmpty)
            }
        }
    }

    /// Once added, a folder helper is listed once, as the added helper.
    @Test func anAddedFolderHelperIsListedOnce() async throws {
        let folder = try Self.helpersFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        _ = try await approvals.add(RemoteLayerCode.file(folder.appending(path: "Clock").path).get().signer, name: "Clock")
        let rows = await RemoteLayerPanes.openable(approvals, appBundle: try Self.appBundle(sample: false), helpersFolder: folder)
        #expect(rows.filter { $0["name"] as? String == "Clock" }.count == 1)
        #expect(rows.first?["inFolder"] == nil)
    }

    /// `remoteLayer.helpers.folder` makes the folder when missing, empty, and answers its path.
    @Test func theFolderMethodMakesTheFolderEmpty() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "helpers-\(UUID().uuidString)/helpers", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        let router = Self.router(RemoteLayerPanes(approvals: RemoteLayerHelperApprovals(storage: .memory())),
                                 app: try Self.appBundle(sample: false), opens: Opens(), folder: folder)
        guard case .success(let reply) = await router.handle(ControlRequest(id: "1", method: "remoteLayer.helpers.folder")) else {
            Issue.record("folder refused")
            return
        }
        #expect(reply["path"] == .string(folder.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    /// NIGHTLY's folder is `cmux-next/helpers`; a tagged build's is under its own `builds/<key>`.
    @Test func theFolderIsThisBuildsOwn() {
        let support = URL(filePath: "/Users/x/Library/Application Support", directoryHint: .isDirectory)
        let nightly = BuildIdentity(bundleID: "com.cmuxterm.app.nightly", bundledTag: nil)
        #expect(RemoteLayerPanes.helpersFolder(build: nightly, applicationSupport: support).path
            == "/Users/x/Library/Application Support/cmux-next/helpers")
        let tagged = BuildIdentity(bundleID: "com.cmuxterm.app.debug.helper-discover", bundledTag: nil)
        #expect(RemoteLayerPanes.helpersFolder(build: tagged, applicationSupport: support).path.hasPrefix(
            "/Users/x/Library/Application Support/cmux-next/builds/"))
        #expect(RemoteLayerPanes.helpersFolder(build: tagged, applicationSupport: support).lastPathComponent == "helpers")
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
