#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
@testable import CmuxMobileTerminal

/// The page's own coverings and its workspace's reach the claim through the
/// model (TerminalModel's `updateCovered`).
@MainActor @Suite struct TerminalModelSizeClaimTests {
    final class Recording: TerminalSession {
        let programName = "zsh"
        let isAlternateScreen = false
        var connectionState: TerminalConnectionState = .connecting(mac: "Mac Studio")
        var told: [Bool] = []
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
        func setClaimsSize(_ claims: Bool) { told.append(claims) }
    }

    private func model() -> (TerminalModel, Recording) {
        let session = Recording()
        return (TerminalModel(session: session, artifactSource: UnavailableArtifactSource(), title: "claim"), session)
    }

    /// A warm neighbour's page appears saying so, then not shown: the claim
    /// every session starts with goes at once.
    @Test func aNeighbourPageGivesUpItsClaimAtOnce() {
        let (model, session) = model()
        model.setPageNeighbour(true)
        model.setCoveredByWorkspace(false)
        model.setPageShown(false)
        #expect(session.told == [false])
        model.setPageNeighbour(false)
        model.setPageShown(true)
        #expect(session.told == [false, true])
    }

    /// The terminal's chat face, a workspace sheet that takes the screen, the
    /// camera: each releases after the delay and claims again when it goes.
    @Test func coveringsReleaseAndClaimAgain() async throws {
        let (model, session) = model()
        model.setPageShown(true)
        #expect(session.told.isEmpty)
        model.setCoveredByWorkspace(true)
        for _ in 0..<300 where session.told.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.told == [false])
        model.setCoveredByWorkspace(false)
        #expect(session.told == [false, true])

        model.showCamera = true
        for _ in 0..<300 where session.told.count == 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.told == [false, true, false])
        model.showCamera = false
        #expect(session.told == [false, true, false, true])
    }

    @Test func theSystemsUIOverTheAppReleasesThroughTheModel() async throws {
        let (model, session) = model()
        model.setPageShown(true)
        model.setAppObscured(true)
        for _ in 0..<300 where session.told.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(session.told == [false])
        model.setAppObscured(false)
        #expect(session.told == [false, true])
    }
}
#endif
