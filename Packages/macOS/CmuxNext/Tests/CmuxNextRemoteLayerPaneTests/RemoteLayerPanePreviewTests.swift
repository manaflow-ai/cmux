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

    /// The strip's notice says what Preview withholds, so a narrow pane wraps it rather than cutting it short, and
    /// its button keeps its whole title. The strip is a quiet header in the window's own theme: in a dark one its
    /// text and button are dark-theme ones, not a fixed light look.
    @Test(arguments: [CGFloat(300), 520, 1100])
    func theStripsNoticeShowsWholeAtEveryWidth(width: CGFloat) throws {
        let status = RemoteLayerStatusView(frame: NSRect(x: 0, y: 0, width: width, height: 300))
        status.appearance = NSAppearance(named: .darkAqua)
        status.showPreview(true)
        status.layoutSubtreeIfNeeded()
        let label = status.previewLabel
        let needed = try #require(label.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 10_000)).height
        #expect(label.frame.height + 0.5 >= needed)
        #expect(label.frame.maxX <= status.previewUse.frame.minX)
        #expect(status.previewUse.frame.width + 0.5 >= status.previewUse.intrinsicContentSize.width)
        #expect(status.previewStrip.frame.maxX <= width + 0.5)
        #expect(status.previewUse.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        #expect(label.textColor == .secondaryLabelColor)
    }

    /// Use This Build on a build whose code is not sealed does not end cmux's question at each start. The strip says
    /// so before the person chooses, whole at every width, and `remoteLayer.state` reports it; a sealed build's
    /// strip keeps the plain notice.
    @Test(arguments: [CGFloat(300), 520, 1100])
    func theStripSaysWhenTheBuildIsNotSealed(width: CGFloat) throws {
        let status = RemoteLayerStatusView(frame: NSRect(x: 0, y: 0, width: width, height: 300))
        status.showPreview(true, notSealed: true)
        status.layoutSubtreeIfNeeded()
        let label = status.previewLabel
        #expect(label.stringValue == RemoteLayerStrings.previewNoticeNotSealed)
        #expect(label.stringValue.hasPrefix(RemoteLayerStrings.previewNotice), "the notice of every Preview, then the disclosure")
        #expect(label.stringValue.count > RemoteLayerStrings.previewNotice.count)
        let needed = try #require(label.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 10_000)).height
        #expect(label.frame.height + 0.5 >= needed, "the disclosure is never cut short")
        #expect(label.frame.maxX <= status.previewUse.frame.minX)
        #expect(status.previewUse.frame.width + 0.5 >= status.previewUse.intrinsicContentSize.width)
        // The button says the same to an assistive app, which reads it apart from the strip's text.
        #expect(status.previewUse.accessibilityLabel() == RemoteLayerStrings.previewUse)
        #expect(status.previewUse.accessibilityHelp() == RemoteLayerStrings.previewNoticeNotSealed)

        status.showPreview(true)
        #expect(label.stringValue == RemoteLayerStrings.previewNotice)
        #expect(status.previewUse.accessibilityHelp() == RemoteLayerStrings.previewNotice)
    }

    @Test func aBuildInPreviewThatIsNotSealedSaysSoUntilItIsUsed() async throws {
        let launcher = Session.StandInLauncher(preview: Self.build, previewNotSealed: true)
        let (session, _, window) = try await Session.running(launcher)
        #expect(session.view.status.previewLabel.stringValue == RemoteLayerStrings.previewNoticeNotSealed)
        #expect(session.report["preview_sealed"] as? Bool == false)
        session.usePreviewedBuild()
        #expect(session.view.status.previewStrip.isHidden)
        #expect(session.report["preview_sealed"] is NSNull)
        window.close()

        let sealed = Session.StandInLauncher(preview: Self.build)
        let (plain, _, other) = try await Session.running(sealed)
        #expect(plain.view.status.previewLabel.stringValue == RemoteLayerStrings.previewNotice)
        #expect(plain.report["preview_sealed"] as? Bool == true)
        other.close()
    }

    /// The launcher reports a build in Preview as not sealed by the same read of the code that admitted it, and
    /// nothing of code that is not in Preview.
    @Test func theLauncherReportsWhetherThePreviewedBuildIsSealed() throws {
        var code = try RemoteLayerCode.file("/bin/sleep").get()
        code.sealed = false
        #expect(RemoteLayerHelperLauncher.notSealed(code.signer, .success(code)))
        #expect(!RemoteLayerHelperLauncher.notSealed(nil, .success(code)), "added code that is not in Preview")
        code.sealed = true
        #expect(!RemoteLayerHelperLauncher.notSealed(code.signer, .success(code)))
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

    /// The refused start alone asks nothing (any program can restart a tab); the person's press on the pane's Add asks
    /// about that build, once per press.
    @Test func codeThePersonHasNotAddedIsBlockedWithAdd() async throws {
        let launcher = Session.StandInLauncher()
        launcher.refuse(with: RemoteLayerHelperLauncher.Failure.notAdded(Self.build))
        let session = RemoteLayerPaneSession(source: Session.source, launcher: launcher)
        var blocks: [RemoteLayerHelperBlock] = []
        session.onBlocked = { blocks.append($0) }
        try await Session.until { if case .blocked = session.phase { true } else { false } }
        #expect(session.view.statusState == "blocked_not_added")
        #expect(blocks.isEmpty)
        #expect(session.report["phase"] as? String == "blocked: not_added")
        session.askAboutBlockedHelper()
        #expect(blocks == [.notAdded(Self.build)])
    }
}
