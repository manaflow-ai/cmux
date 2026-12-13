import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

/// A new build of a helper built on this Mac runs in Preview: it draws and an agent can drive it, but none of the
/// person's input reaches it until they choose Use This Build (PROTOCOL.md, "Which helpers cmux shows"). A start of
/// code the person has not added is refused, and the pane offers Add.
@MainActor @Suite(.serialized)
struct RemoteLayerPanePreviewTests {
    typealias Session = RemoteLayerPaneSessionTests

    static let build = RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: String(repeating: "b", count: 40),
                                               path: "/Applications/Stand In.app")

    static func keys(_ helper: Session.StandInHelper) -> Int {
        helper.messages.filter { $0.type == "text" || $0.type == "key" }.count
    }

    @Test func thePersonsInputNeverReachesABuildInPreview() async throws {
        let launcher = Session.StandInLauncher(preview: Self.build)
        let (session, helper, window) = try await Session.running(launcher)
        #expect(session.preview == Self.build)
        #expect(session.report["preview"] as? Bool == true)
        session.view.insertText("secret", replacementRange: NSRange(location: NSNotFound, length: 0))
        session.view.sendEdit("paste:")
        try await Task.sleep(for: .milliseconds(100)) // test: proves nothing arrives
        #expect(Self.keys(helper) == 0)
        #expect(!helper.messages.contains { $0.type == "edit" })
        window.close()
    }

    @Test func anAgentStillDrivesABuildInPreview() async throws {
        let launcher = Session.StandInLauncher(preview: Self.build)
        let (session, helper, window) = try await Session.running(launcher)
        session.agentDriving = true
        session.view.insertText("from the agent", replacementRange: NSRange(location: NSNotFound, length: 0))
        session.agentDriving = false
        try await Session.until { Self.keys(helper) == 1 }
        window.close()
    }

    @Test func useThisBuildLetsThePersonsInputThrough() async throws {
        let launcher = Session.StandInLauncher(preview: Self.build)
        let (session, helper, window) = try await Session.running(launcher)
        var asked: [RemoteLayerHelperSigner] = []
        session.onUseBuild = { build, _ in asked.append(build) }
        session.useBuildPressed(nil)
        #expect(asked == [Self.build])
        session.usePreviewedBuild()
        #expect(session.preview == nil)
        session.view.insertText("typed", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Session.until { Self.keys(helper) == 1 }
        window.close()
    }

    /// Use This Build counts only the person's own click, begun after the strip showed: a key, an Accessibility press
    /// (no event) or a click another process posted is not taken.
    @Test func useThisBuildTakesOnlyThePersonsClick() async throws {
        let panes = RemoteLayerPanes()
        await panes.approvals.add(RemoteLayerHelperSigner(identifier: "stand-in", teamID: nil, cdhash: String(repeating: "a", count: 40),
                                                          path: Self.build.path), name: "Stand In")
        let launcher = Session.StandInLauncher(preview: Self.build)
        let (session, _, window) = try await Session.running(launcher)
        session.previewShownAt = 0
        panes.prompt.isPersonEvent = { _ in false }
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 1_000,
                                                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        panes.useBuild(Self.build, event: nil, session: session)
        panes.useBuild(Self.build, event: click, session: session)
        try await Task.sleep(for: .milliseconds(100)) // test: proves the build stays in Preview
        #expect(session.preview == Self.build)
        panes.prompt.isPersonEvent = { _ in true }
        panes.useBuild(Self.build, event: click, session: session)
        try await Session.until { session.preview == nil }
        #expect(await panes.approvals.all().first?.cdhash == Self.build.cdhash)
        window.close()
    }

    @Test func codeThePersonHasNotAddedIsBlockedWithAdd() async throws {
        let launcher = Session.StandInLauncher()
        launcher.refuse(with: RemoteLayerHelperLauncher.Failure.notAdded(Self.build))
        let session = RemoteLayerPaneSession(source: Session.source, launcher: launcher)
        var blocks: [RemoteLayerHelperBlock] = []
        session.onBlocked = { blocks.append($0) }
        try await Session.until { if case .blocked = session.phase { true } else { false } }
        #expect(session.view.statusState == "blocked_not_added")
        #expect(blocks == [.notAdded(Self.build)])
        #expect(session.report["phase"] as? String == "blocked: not_added")
        session.askAboutBlockedHelper()
        #expect(blocks.count == 2)
    }
}
