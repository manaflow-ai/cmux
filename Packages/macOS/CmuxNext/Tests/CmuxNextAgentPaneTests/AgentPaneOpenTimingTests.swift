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
        let line = AgentPaneOpenTiming(kind: .cold).paintedLine(ms: 850, waits: waits, keptTail: false, engine: "cef", session: "s1", seen: true)
        #expect(line == "chat-open painted ms=850 kind=cold steps=handshake,connected,attached kept_tail=false late=false engine=cef session=s1 seen=true")
    }

    @Test func notLoadedLineSaysWhereTheOpenStopped() {
        var waits = AgentPaneOpenWaits()
        #expect(AgentPaneOpenTiming.lastStep(waits) == "none")
        waits.ran(.handshake)
        let line = AgentPaneOpenTiming(kind: .cold).notLoadedLine(waits: waits, handshake: true, documentDrew: nil, engine: "webkit", session: nil, seen: false)
        #expect(line == "chat-open not loaded in 10s kind=cold last_step=handshake handshake=true document_drew=unknown engine=webkit session=none seen=false")
    }

    @Test func aPaintAfterTheTenSecondLineIsMarkedLate() {
        var timing = AgentPaneOpenTiming(kind: .adopt)
        timing.markReportedNotLoaded()
        let line = timing.paintedLine(ms: 14000, waits: AgentPaneOpenWaits(), keptTail: true, engine: "cef", session: "s2", seen: true)
        #expect(line.contains("late=true"))
    }
}
