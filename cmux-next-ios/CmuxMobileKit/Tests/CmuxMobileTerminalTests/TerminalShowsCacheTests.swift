#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDesign
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// Leo, 2026-11-12, on LTE: "wack reconnection state / just show the cache".
@MainActor
@Suite struct TerminalShowsCacheTests {
    @MainActor
    final class Silent: TerminalSession {
        let programName = "zsh"
        let isAlternateScreen = false
        var connectionState: TerminalConnectionState = .connecting(mac: "Mac Studio")
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() {}
    }

    static func frame() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).image { _ in }
    }

    private func makeModel(delay: Duration = QuietStatusGate.threshold) -> TerminalModel {
        TerminalModel(session: Silent(), artifactSource: UnavailableArtifactSource(), title: "interim-coord",
                      quietStatus: QuietStatusGate(delay: delay))
    }

    /// A cached frame wins over the skeleton in every state; the skeleton is
    /// only for a terminal never opened on this phone.
    @Test func theCachedFrameNeverGivesWayToTheSkeleton() {
        #expect(TerminalConnectingView.content(hasLastFrame: true, showsPlaceholder: true) == .lastFrame)
        #expect(TerminalConnectingView.content(hasLastFrame: true, showsPlaceholder: false) == .lastFrame)
        #expect(TerminalConnectingView.content(hasLastFrame: false, showsPlaceholder: true) == .skeleton)
        #expect(TerminalConnectingView.content(hasLastFrame: false, showsPlaceholder: false) == .nothing)
    }

    @Test func theCoverEndsAtTheComposerTop() {
        #expect(TerminalConnectingView.coverBottom(height: 800, rowsLift: 120) == 680)
        #expect(TerminalConnectingView.coverBottom(height: 800, rowsLift: nil) == 800)
        #expect(TerminalConnectingView.coverBottom(height: 800, rowsLift: -5) == 800)
        #expect(TerminalConnectingView.coverBottom(height: 100, rowsLift: 300) == 0)
    }

    /// Connection changes keep the cached frame (only drawn live rows replace it).
    @Test func connectionChangesKeepTheCachedFrame() {
        let model = makeModel()
        let frame = Self.frame()
        model.restoreLastFrame(frame)
        for state in [TerminalConnectionState.connecting(mac: "Mac Studio"), .failed(message: "x"), .reattaching(mac: "Mac Studio"),
                      .offline(mac: "Mac Studio"), .connecting(mac: "Mac Studio")] {
            model.ingest(.connection(state))
            #expect(model.coldFrame === frame, "\(state) dropped the cached frame")
        }
    }

    /// The page's cover draws the kept frame whenever there is one, the skeleton only for a page
    /// never opened here while it connects, and nothing over a warm or live surface.
    @Test func thePageCoverFollowsTheFrame() {
        let states: [TerminalConnectionState] = [.connecting(mac: "Mac Studio"), .reattaching(mac: "Mac Studio"),
                                                 .offline(mac: "Mac Studio"), .failed(message: "x"), .attached]
        for state in states {
            #expect(TerminalPageCover.shown(state, hasFrame: true) == .frame, "\(state)")
        }
        #expect(TerminalPageCover.shown(.connecting(mac: nil), hasFrame: false) == .skeleton)
        for state in states.dropFirst() {
            #expect(TerminalPageCover.shown(state, hasFrame: false) == .nothing, "\(state)")
        }
    }

    /// The cover lies over the rows and under the key row and the composer, so they are whole in
    /// every state of the link (Aziz, 2026-12-03: "the composer bar must always exist in its
    /// entire form"). Over the page, a kept frame (opaque, page-sized) hid them until the attach.
    @Test func theCoverLiesUnderTheDock() throws {
        let model = makeModel()
        model.restoreLastFrame(Self.frame())
        let screen = TerminalViewController(model: model, chrome: .embedded)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        screen.setEmbeddedInsets(UIEdgeInsets(top: 62, left: 0, bottom: 90, right: 0))
        screen.view.layoutIfNeeded()
        let cover = try #require(screen.coverView)
        let order = screen.view.subviews
        let coverAt = try #require(order.firstIndex(of: cover))
        let dockAt = try #require(order.firstIndex(of: screen.dockView))
        #expect(coverAt < dockAt, "the cover is drawn over the key row and the composer")
        #expect(!cover.isUserInteractionEnabled, "the cover takes no touches")
        #expect(abs(cover.frame.maxY - (844 - 90)) < 0.5, "the cover ends where the page's toolbar begins")
        #expect(!screen.dockView.isHidden && screen.dockView.alpha == 1)
    }

    @Test func theQuietLineWaitsForTheThreshold() async throws {
        let quiet = makeModel()
        quiet.ingest(.connection(.reattaching(mac: "Mac Studio")))
        #expect(quiet.connectionLine == nil, "nothing for the first 10 s")

        let model = makeModel(delay: .milliseconds(60))
        model.ingest(.connection(.attached))
        model.ingest(.connection(.reattaching(mac: "Mac Studio")))
        #expect(model.connectionLine == nil)
        for _ in 0..<200 where model.connectionLine == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.connectionLine == "Reconnecting to Mac Studio…")
        // Retries keep the first instant; a failure after them reads plainly.
        model.ingest(.connection(.failed(message: "daemon channel closed")))
        #expect(model.connectionLine == "Can't reach this terminal")
        model.ingest(.connection(.attached))
        #expect(model.connectionLine == nil)
    }

    @Test func quietLinesNeverCarryTransportWords() {
        for state in [TerminalConnectionState.connecting(mac: nil), .reattaching(mac: "Mac Studio"), .offline(mac: nil),
                      .failed(message: "daemon channel closed")] {
            let line = state.quietLine ?? ""
            #expect(!line.isEmpty)
            #expect(!line.contains("daemon") && !line.contains("channel"), "\(line)")
        }
        #expect(TerminalConnectionState.attached.quietLine == nil)
    }

    /// Aziz, 2026-12-03: "get rid of this shell completed completely, I should never see this".
    /// A shell the Mac says ended reads as the Mac's status line does, at once ("Process exited"),
    /// by the composer: no card, no 10 s wait. Restarted, the line goes.
    @Test func anEndedShellSaysProcessExitedAtOnceInTheMacsWords() {
        let model = makeModel()
        model.ingest(.connection(.attached))
        #expect(model.connectionLine == nil)
        model.shellEnded = true
        #expect(model.connectionLine == "Process exited")
        // Its line stays the Mac's while the link is down too: never "Reconnecting…" for a shell that ended.
        model.ingest(.connection(.reattaching(mac: "Mac Studio")))
        #expect(model.connectionLine == "Process exited")
        model.shellEnded = false
        model.ingest(.connection(.attached))
        #expect(model.connectionLine == nil)
    }
}
#endif
