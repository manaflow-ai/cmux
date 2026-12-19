import CmuxNextControl
@testable import CmuxNextRemoteLayerPane
import CmuxNextSettings
import Darwin
import Foundation
import Testing

@MainActor @Suite
struct RemoteLayerHelperTrustTests {
    private static let path = "/bin/sleep"

    @Test func developerIDRequiresAnAppleIssuedDistributionCertificateAndASeal() {
        #expect(RemoteLayerCode.requirement(RemoteLayerCode.developerIDRequirement) != nil)
        for sealed in [false, true] {
            for team in [nil, "ABCDE12345"] {
                for developerID in [false, true] {
                    let check: (String) -> Bool = { $0 == RemoteLayerCode.developerIDRequirement && developerID }
                    #expect(RemoteLayerCode.allowed(by: .any, sealed: sealed, teamID: team, satisfies: check))
                    let allowed = RemoteLayerCode.allowed(by: .developerID, sealed: sealed, teamID: team, satisfies: check)
                    #expect(allowed == (sealed && team != nil && developerID))
                }
            }
        }
    }

    @Test func sourceTrustPrecedesOwnCodeApprovalPreviewAndShowOnce() async throws {
        var code = try RemoteLayerCode.file(Self.path).get()
        #expect(!code.satisfies(RemoteLayerCode.developerIDRequirement))
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let own = RemoteLayerOwnCode(helpers: [code.signer])
        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals, ownCode: own)
        #expect(try launcher.admit(.success(code), launched: true) == nil)
        let refusal = RemoteLayerHelperLauncher.Failure.notAllowedSource(code.signer.path)
        #expect(throws: refusal) { try launcher.admit(.success(code), launched: true, sources: .developerID) }
        let block = RemoteLayerHelperBlock(refusal)
        #expect(block == .notAllowedSource)
        #expect(block?.signer == nil)

        let other = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs(), approvals: approvals)
        var old = code.signer
        old.cdhash = String(repeating: "0", count: 40)
        old.cdhashes = [old.cdhash]
        _ = await approvals.add(old, name: "old")
        #expect(try other.admit(.success(code)) != nil)
        #expect(throws: refusal) { try other.admit(.success(code), sources: .developerID) }
        _ = await approvals.add(code.signer, name: "sleep")
        code.sealed = false
        #expect(try other.admit(.success(code), once: code.signer) == nil)
        #expect(throws: refusal) { try other.admit(.success(code), once: code.signer, sources: .developerID) }
    }

    private final class NoActions: ControlActionExecutor {
        func performAction(_ request: ControlActionRequest) -> ControlActionOutcome { .ran }
    }

    @Test func openShowsThePolicyBlockWithoutAnApprovalCardOrProcess() async throws {
        let panes = RemoteLayerPanes(sourcePolicy: .init(.developerID))
        let card = RemoteLayerControlMethodsTests.Card(panes, answer: .added)
        let check = await panes.check(path: Self.path)
        #expect(check.json["signed"] as? Bool == true)
        #expect(check.json["code"] as? String == "not_allowed_source")
        #expect(check.json["next"] == nil)
        #expect(check.problem?.contains("Developer ID") == true)
        let router = ControlRouter(identity: ControlIdentity(version: "test", build: "1", bundleID: nil, tag: nil, processID: 0),
                                   executor: NoActions(), configuration: .init(requestDeadline: .seconds(30)))
        router.register(RemoteLayerControlMethods.make(panes, appBundle: URL(filePath: "/nonexistent.app"), caller: { _ in nil },
                                                       open: { _, source in
                                                           panes.prepare("t", source: source)
                                                           return ["tab": "t"]
                                                       }))
        let add = ControlRequest(id: "1", method: "remoteLayer.helpers.add", params: ["path": .string(Self.path)])
        guard case .failure(let error) = await router.handle(add) else {
            Issue.record("a blocked helper could be added")
            return
        }
        #expect(error.code == "not_allowed_source")
        let open = ControlRequest(id: "2", method: "remoteLayer.open", params: ["path": .string(Self.path)])
        guard case .success = await router.handle(open) else {
            Issue.record("the blocked pane did not open")
            return
        }
        let session = panes.session(for: "t")
        defer { panes.close("t") }
        try await RemoteLayerPaneSessionTests.until { session.phase == .blocked(.notAllowedSource) }
        #expect(session.report["phase"] as? String == "blocked: not_allowed_source")
        #expect(panes.helpers.current.isEmpty)
        #expect(card.shown.isEmpty)
        #expect(await panes.approvals.all().isEmpty)
    }

    @Test func anExistingGrantCannotBeRaisedForABlockedSource() async throws {
        let panes = RemoteLayerPanes(sourcePolicy: .init(.developerID))
        let signer = try RemoteLayerCode.file(Self.path).get().signer
        _ = await panes.approvals.add(signer, name: "sleep", access: .see)
        let card = RemoteLayerControlMethodsTests.Card(panes, answer: .added)
        let result = await panes.setAccess(signer.path, to: .control, requester: .person)
        #expect(result["code"] as? String == "not_allowed_source")
        #expect(card.shown.isEmpty)
        #expect(await panes.approvals.all().first?.access == .see)
    }

    @Test func anAttachedListenerIsSubjectToTheSamePolicy() async throws {
        let path = "/tmp/rlp-trust-\(getpid()).sock"
        let listener = try RemoteLayerEmbeddedAppTests.listen(at: path)
        defer {
            Darwin.close(listener)
            unlink(path)
        }
        let panes = RemoteLayerPanes(sourcePolicy: .init(.developerID))
        let check = await panes.check(socket: path)
        #expect(check.json["code"] as? String == "not_allowed_source")
        let signer = try #require(check.signer)
        let launcher = RemoteLayerHelperLauncher(running: panes.helpers, sourcePolicy: panes.sourcePolicy)
        await #expect(throws: RemoteLayerHelperLauncher.Failure.notAllowedSource(signer.path)) {
            _ = try await launcher.start(.attach(socket: path))
        }
    }

    @Test func aRestoreBeforeTheFirstLoadDoesNotAssumeAnySourceIsAllowed() {
        #expect(RemoteLayerHelperSourcePolicy(settings: { nil }).current() == .developerID)
    }
}
