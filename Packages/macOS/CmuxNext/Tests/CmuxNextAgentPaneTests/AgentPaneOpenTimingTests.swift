import Foundation
@testable import CmuxNextAgentPane
import Testing

/// The Release chat-open line (``AgentPaneOpenTiming``): what a NIGHTLY's `log show` reads to say how long
/// chats take to load and where an unloaded one stopped (Leo, 2026-11-28: "anyways it mostly just doesnt load").
struct AgentPaneOpenTimingTests {
    @Test func elapsedCountsMillisecondsFromTheStart() {
        let start = ContinuousClock.now
        let timing = AgentPaneOpenTiming(kind: .adopt, started: start)
        #expect(timing.elapsedMs(at: start + .milliseconds(1234)) == 1234)
        #expect(timing.elapsedMs(at: start + .seconds(12)) == 12000)
    }

    @Test func paintedLineNamesTheStepsTheOpenRan() {
        var waits = AgentPaneOpenWaits()
        waits.ran(.handshake)
        waits.ran(.connected)
        waits.paint(chat: true, fromKeptTail: false)
        let line = AgentPaneOpenTiming(kind: .cold, launchMs: 6100).completionLine(
            ms: 850, waits: waits, keptTail: false, engine: "cef", session: "s1", seen: true, pageReportedPaint: true
        )
        #expect(line == "chat-open painted ms=850 kind=cold steps=handshake,connected,attached kept_tail=false late=false engine=cef session=s1 seen=true launch_ms=6100")
    }

    @Test func timeoutRevealDoesNotClaimAPaint() {
        var waits = AgentPaneOpenWaits()
        waits.ran(.handshake)
        var timing = AgentPaneOpenTiming(kind: .cold, launchMs: 6100)
        timing.markReportedNotLoaded()
        let line = timing.completionLine(
            ms: 16000, waits: waits, keptTail: false, engine: "cef", session: "s1", seen: true, pageReportedPaint: false
        )
        #expect(line == "chat-open revealed without paint report ms=16000 kind=cold steps=handshake kept_tail=false late=true engine=cef session=s1 seen=true launch_ms=6100")
    }

    @Test func notLoadedLineSaysWhereTheOpenStopped() {
        var waits = AgentPaneOpenWaits()
        #expect(AgentPaneOpenTiming.lastStep(waits) == "none")
        waits.ran(.handshake)
        let line = AgentPaneOpenTiming(kind: .cold, launchMs: nil).notLoadedLine(waits: waits, handshake: true, documentDrew: nil, engine: "webkit", session: nil, seen: false)
        #expect(line == "chat-open not loaded in 10s kind=cold last_step=handshake handshake=true document_drew=unknown engine=webkit session=none seen=false newtab_held=false launch_ms=unknown")
        waits.ran(.connected)
        let held = AgentPaneOpenTiming(kind: .cold, launchMs: 6100).notLoadedLine(waits: waits, handshake: true, documentDrew: true, engine: "webkit", session: nil, seen: true, newTabHeld: true)
        #expect(held == "chat-open not loaded in 10s kind=cold last_step=connected handshake=true document_drew=true engine=webkit session=none seen=true newtab_held=true launch_ms=6100")
    }

    @Test func aPaintAfterTheTenSecondLineIsMarkedLate() {
        var timing = AgentPaneOpenTiming(kind: .adopt)
        timing.markReportedNotLoaded()
        let line = timing.completionLine(
            ms: 14000, waits: AgentPaneOpenWaits(), keptTail: true, engine: "cef", session: "s2", seen: true,
            pageReportedPaint: true
        )
        #expect(line.contains("late=true"))
    }

    /// `launch_ms` tells a relaunch's restored tabs (every open moments after the process started) from
    /// the chats opened later: Leo's 11-30 NIGHTLY read had all 4 opens cold at 6.4 s, at once.
    @Test func launchMsIsTheOpensDistanceFromTheProcessStart() {
        let start = Date(timeIntervalSince1970: 1_000)
        let startUs = UInt64(1_000_000_000)
        #expect(AgentPaneOpenTiming.msSinceProcessStart(now: start.addingTimeInterval(6.4), startUs: startUs) == 6400)
        #expect(AgentPaneOpenTiming.msSinceProcessStart(now: start.addingTimeInterval(-1), startUs: startUs) == 0)
        #expect(AgentPaneOpenTiming.msSinceProcessStart(now: start, startUs: nil) == nil)
        // This test process has a start the kernel says, so an open made now reads one.
        #expect(AgentPaneOpenTiming(kind: .cold).launchMs != nil)
    }
}
