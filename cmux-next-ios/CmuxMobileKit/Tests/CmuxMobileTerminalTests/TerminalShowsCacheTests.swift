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

    /// A page waiting on its Mac draws its own last frame (a Ghostty render in the Mac's theme, font
    /// and grid) or, with none, the skeleton: never the Mac's plain screen text re-wrapped on the
    /// phone. Leo, 2026-12-01: "we wanted the old behaviour / the text symbols are literally what's
    /// on the mac / resized to phone width / not just this".
    @Test func thePageNeverDrawsTheMacsPlainText() {
        // The cover has no text case at all: a frame, the skeleton, or nothing.
        #expect(TerminalConnectingView.content(hasLastFrame: true, showsPlaceholder: true) == .lastFrame)
        #expect(TerminalConnectingView.content(hasLastFrame: false, showsPlaceholder: true) == .skeleton)
        // Screen text alone is no saved copy: past the bound the page says so, with Retry.
        #expect(TerminalTabPage.hasSavedCopy(coldFrame: nil) == false)
        #expect(TerminalTabPage.hasSavedCopy(coldFrame: Self.frame()) == true)
    }

    /// The Mac's screen text on a tab's grid card (never on the page) draws in its terminal foreground and
    /// font, as the Ghostty surface does, not in fixed white system monospace.
    @Test func theStandInTextTakesTheMacsThemeAndFont() throws {
        var theme = try #require(CmuxMobileTerminalTheme(lines: ["background = #1a1b26", "foreground = #c0caf5"]))
        theme.fontFamily = "Menlo"
        let style = TerminalCardScreenText.style(theme)
        #expect(style.foreground == theme.foregroundColor)
        // Follow-up to #70514: the foreground comes with its background, so a light theme's
        // dark rows never draw on the dark page.
        #expect(style.background == theme.backgroundColor)
        #expect(TerminalCardScreenText.style(nil).background == nil)
        #expect(style.fontFamily == "Menlo")
        theme.fontFamily = "No Such Font Family"
        #expect(TerminalCardScreenText.style(theme).fontFamily == nil)
        #expect(TerminalCardScreenText.style(nil).fontFamily == nil)
    }

    /// Follow-up to #70514: while a page waits on its Mac, its kept frame (a Ghostty render at
    /// the phone's grid) stays even after the Mac's screen text arrives or changes.
    @Test func theKeptFrameOutlivesNewerScreenText() {
        let model = TerminalModel(session: MockTerminalSession(playsIntro: false), artifactSource: UnavailableArtifactSource())
        let frame = Self.frame()
        model.restoreLastFrame(frame)
        model.cardScreenText = "$ ls"
        model.cardScreenText = "$ make"
        #expect(model.coldFrame === frame)
        #expect(TerminalTabPage.hasSavedCopy(coldFrame: model.coldFrame))
    }

    /// Follow-up to #70514: a family name resolves to that family's monospaced face
    /// (UIFont(name:) wants a font name, and missed); a missing or proportional family falls back
    /// to the system monospaced font; the cell width is the face's measured advance, not 0.6 em.
    @Test func theStandInFontIsARealMonospacedFace() {
        let menlo = TerminalCardScreenText.font(family: "Menlo", size: 12)
        #expect(menlo.familyName == "Menlo")
        #expect(TerminalCardScreenText.isMonospaced(menlo))
        #expect(TerminalCardScreenText.isMonospaced(TerminalCardScreenText.font(family: "No Such Font Family", size: 12)))
        #expect(TerminalCardScreenText.font(family: "Helvetica Neue", size: 12).familyName != "Helvetica Neue")
        let size = TerminalCardScreenText.fittingSize(family: "Menlo", columns: 80, width: 400)
        let advance = TerminalCardScreenText.advance(TerminalCardScreenText.font(family: "Menlo", size: size))
        #expect(abs(advance * 80 - (400 - 12)) < 1)
    }

    /// The link's own line (a network that blocks it) is the stalled panel's reason, over the
    /// generic words; "Offline" alone adds nothing to the title.
    @Test func theStalledPanelPrefersTheLinksOwnLine() {
        #expect(TerminalLoadStalledPanel.notice(.offline(mac: "Mac Studio"), linkStatus: "This network blocks the connection")?.detail
            == "This network blocks the connection")
        #expect(TerminalLoadStalledPanel.notice(.offline(mac: "Mac Studio"), linkStatus: "Offline")?.detail
            == "The terminal opens when it is back.")
        #expect(TerminalLoadStalledPanel.notice(.failed(message: "x"), linkStatus: "Blocked")?.detail == "Blocked")
        #expect(TerminalLoadStalledPanel.notice(.reattaching(mac: "Mac Studio"), linkStatus: "Blocked")?.detail == "Trying again.")
    }

    /// The offline subtitle says how old the saved copy is, and only when the page shows one.
    @Test func theOfflineLineSaysHowOldTheSavedCopyIs() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let model = makeModel()
        #expect(model.savedCopyAgePhrase(since: now.addingTimeInterval(-20), now: now) == "updated just now")
        #expect(model.savedCopyAgePhrase(since: now.addingTimeInterval(-185), now: now) == "updated 3 min ago")
        #expect(model.savedCopyAgePhrase(since: now.addingTimeInterval(-7300), now: now) == "updated 2 h ago")
        #expect(model.offlineSubtitle(nil) == nil)
        // Nothing of the Mac's on the page: no age to tell.
        model.restoreSavedAt(now.addingTimeInterval(-185))
        #expect(model.offlineSubtitle("Mac offline", now: now) == "Mac offline")
        model.restoreLastFrame(Self.frame())
        #expect(model.offlineSubtitle("Mac offline", now: now) == "Mac offline · updated 3 min ago")
        // An older date never replaces a newer one.
        model.restoreSavedAt(now.addingTimeInterval(-9000))
        #expect(model.offlineSubtitle("Mac offline", now: now) == "Mac offline · updated 3 min ago")
    }

    /// A cover with no kept frame ends at the composer's top, never under the composer bar
    /// (iOS regression row 20, Aziz 2026-11-26: "the loading terminal placeholder shouldnt leak
    /// under the composer bar").
    @Test func theCoverEndsAtTheComposersTop() {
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

    @Test func theQuietLineWaitsForTheThreshold() async throws {
        let quiet = makeModel()
        quiet.ingest(.connection(.reattaching(mac: "Mac Studio")))
        #expect(quiet.connectionLine == nil, "nothing for the first 10 s")

        // A gate already past its bound shows at once, on this actor: no timer to race a loaded
        // main actor (CI ran a 60 ms gate past a 5 s wait while other suites drew frames).
        let model = makeModel(delay: .zero)
        model.ingest(.connection(.attached))
        model.ingest(.connection(.reattaching(mac: "Mac Studio")))
        #expect(model.quietStatus.isShown)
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
}
#endif
