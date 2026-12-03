import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The phone's warm ahead (Aziz, 2026-12-02): a finger on a workspace row or a tab card attaches
/// that tab's terminal before its page exists, and the page built after the lift adopts that
/// attach. Before, the page started its own attach when it was built, so its first frames showed
/// a stale frame and then the Mac's replay. These run against a fake Mac daemon over the real
/// channel code.
@MainActor @Suite struct DaemonTerminalAttachAheadTests {
    @Test func thePageAdoptsTheAttachAheadWithItsReplayAndNoSecondAttach() async throws {
        let mac = StreamingMac()
        mac.daemon.afterAttach = nil
        mac.daemon.replay = "row 1\r\n$ "
        let session = DaemonTerminalSession.patient(surface: 7, clientInfo: ["device_kind": "iphone"]) {
            DaemonClient(channel: mac.openChannel())
        }
        defer { session.stop() }
        var spoiled = false
        #expect(session.startAhead { spoiled = true })
        #expect(session.isAhead)
        try await waitUntil { session.isAttached }
        #expect(session.isAttached, "the attach ahead never attached")
        #expect(mac.commands("attach-surface").count == 1)
        // A tab nobody opened yet claims no size: the Mac's pane keeps its grid.
        #expect(mac.commands("resize-surface").isEmpty)
        #expect(mac.commands("attach-surface").first?["cols"] == nil)
        mac.output("live 1\r\n")

        // The page is built: it gets the replay at once, from what the attach brought.
        var outputs: [String] = []
        var connections: [TerminalConnectionState] = []
        session.start { event in
            switch event {
            case .output(let data): outputs.append(String(decoding: data, as: UTF8.self))
            case .connection(let state): connections.append(state)
            default: break
            }
        }
        #expect(!session.isAhead)
        #expect(outputs.joined().contains("row 1\r\n$ "), "the page waited for a replay the attach ahead already had: \(outputs)")
        #expect(connections.last == .attached, "the page started on \(connections)")
        // Live output keeps coming to the page, after the replay.
        try await waitUntil { outputs.joined().contains("live 1\r\n") }
        let all = outputs.joined()
        let replayAt = try #require(all.range(of: "row 1"))
        let liveAt = try #require(all.range(of: "live 1"), "live output after the attach ahead never reached the page")
        #expect(replayAt.lowerBound < liveAt.lowerBound)
        mac.output("live 2\r\n")
        try await waitUntil { outputs.joined().contains("live 2\r\n") }
        #expect(outputs.joined().contains("live 2\r\n"))
        // One attach for the touch and the page together.
        #expect(mac.commands("attach-surface").count == 1, "the page attached again")
        #expect(!spoiled)
    }

    /// A Fit to Phone page claims its size once it adopts the session: the attach ahead
    /// claimed none, and the page's claimer (which assumes a session starts claiming) is obeyed.
    /// (What the page draws meanwhile: ``aClaimingPageNeverDrawsTheMacsGridTheAttachAheadBrought()``.)
    @Test func theAdoptingPageClaimsItsSizeAndNothingWasClaimedBefore() async throws {
        let mac = StreamingMac()
        mac.daemon.afterAttach = nil
        let session = DaemonTerminalSession.patient(surface: 7, clientInfo: ["device_kind": "iphone"]) {
            DaemonClient(channel: mac.openChannel())
        }
        defer { session.stop() }
        #expect(session.startAhead {})
        try await waitUntil { session.isAttached }
        session.resize(columns: 54, rows: 42)
        try await Task.sleep(for: .milliseconds(100))
        #expect(mac.commands("resize-surface").isEmpty, "a tab nobody opened resized the Mac's pane")
        session.start { _ in }
        session.resize(columns: 54, rows: 42)
        try await waitUntil { !mac.commands("resize-surface").isEmpty }
        let claim = try #require(mac.commands("resize-surface").last, "the adopting page never claimed its size")
        #expect(claim["cols"] as? Int == 54)
        #expect(claim["rows"] as? Int == 42)
    }

    /// A Fit to Phone page (the default) adopting an attach ahead: that attach claimed no size, so
    /// the Mac replayed its own grid. The page never draws it: it is held while the page's claim
    /// goes out, and the Mac's answer at the phone's grid is the page's first screen (no wide
    /// load-in, then a reflow).
    @Test func aClaimingPageNeverDrawsTheMacsGridTheAttachAheadBrought() async throws {
        let daemon = FakeTerminalDaemon()
        daemon.afterAttach = nil
        let link = MockMacLink { service, line in daemon.respond(service, line) }
        let session = DaemonTerminalSession.patient(surface: 7, clientInfo: ["device_kind": "iphone"]) {
            DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        }
        defer { session.stop() }
        session.reclaimWait = .seconds(30)
        #expect(session.startAhead {})
        try await waitUntil { session.isAttached }
        #expect(session.isAttached, "the attach ahead never attached")
        #expect(daemon.recorded.filter { $0["cmd"] as? String == "resize-surface" }.isEmpty)

        // The page: its size, then its start (viewDidLayoutSubviews), claiming as a Fit to Phone page does.
        var events: [TerminalSessionEvent] = []
        session.resize(columns: 50, rows: 20)
        session.start { events.append($0) }
        #expect(!events.contains(.hostGrid(columns: 80, rows: 24)), "the page drew the Mac's grid the attach ahead brought: \(events)")
        try await waitUntil { !daemon.recorded.filter { $0["cmd"] as? String == "resize-surface" }.isEmpty }
        let claim = try #require(daemon.recorded.last { $0["cmd"] as? String == "resize-surface" }, "the adopting page never claimed its size")
        #expect(claim["cols"] as? Int == 50)
        #expect(claim["rows"] as? Int == 20)

        // The Mac answers at the phone's grid: that is the page's first grid.
        let narrow = Data("narrow-rows".utf8)
        session.handle(FakeTerminalDaemon.line(["event": "resized", "surface": 7, "cols": 50, "rows": 20,
                                                "replay": narrow.base64EncodedString()]))
        let grids = events.compactMap { if case .hostGrid(let c, let r) = $0 { "\(c)x\(r)" } else { nil } }
        #expect(grids == ["50x20"], "the page's grids: \(grids)")
        #expect(events.last == .output(narrow))
    }

    @Test func anAttachAheadLetGoClosesItsChannel() async throws {
        let mac = StreamingMac()
        mac.daemon.afterAttach = nil
        let session = DaemonTerminalSession.patient(surface: 7) { DaemonClient(channel: mac.openChannel()) }
        #expect(session.startAhead {})
        try await waitUntil { mac.attachedChannels == 1 }
        session.stop()
        try await waitUntil { mac.attachedChannels == 0 }
        #expect(mac.attachedChannels == 0, "a let-go attach ahead kept its channel open")
        #expect(!session.isAhead)
    }

    @Test func aStartedSessionCannotStartAhead() {
        let mac = StreamingMac()
        let session = DaemonTerminalSession.patient(surface: 7) { DaemonClient(channel: mac.openChannel()) }
        defer { session.stop() }
        session.start { _ in }
        #expect(!session.startAhead {})
        #expect(!session.isAhead)
    }

    private func waitUntil(attempts: Int = 300, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<attempts where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
