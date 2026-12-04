import CmuxNextAgentLanes
import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import os
import Testing
@testable import CmuxNextApp

/// The turn-state feed checks the acpmux socket's path off the main thread: a disk read can block. The checks run one
/// at a time and their answers reach the main thread in the order they were asked, so a check that comes back late is
/// followed by the later one, never the other way round, and the feed then delivers a chat's states in order.
@MainActor
@Suite(.serialized)
struct AgentTurnStateSocketCheckTests {
    @Test func aLateSocketCheckIsFollowedByTheLaterOneAndAChatsStatesArriveInOrder() async throws {
        let acpmux = try StandInAcpmux(sessions: [AgentChatDoneDotTests.summary("s1", turn: "t1", unread: true)])
        let folder = FileManager.default.temporaryDirectory.appending(path: "turn-state-socket-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() } // a failed setup leaves no check waiting
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let path = folder.path
        let check: @Sendable (String) -> AgentSocketCheck = { socket in
            let call = calls.withLock { count in
                count += 1
                return count
            }
            switch call {
            case 1: return .absent(directory: path) // at the start: the feed waits for the socket in the folder
            case 2:
                gate.wait() // the first folder change: it answers late, with what it read before the socket came
                return .absent(directory: path)
            default: return AgentSocketCheck.read(socket)
            }
        }
        let turns = AgentTurnStateStore()
        let feed = AgentTurnStateFeed(socketPath: acpmux.path, turns: turns, socketCheck: check)
        feed.start(localHost: AgentChatDoneDotTests.host)
        let mapping = StatusMapping(turns: turns, seen: ProgramStatusSeenStore())
        let tab = AgentChatDoneDotTests.chatTab("s1")

        // Changes in the folder until one reaches a check (the folder's watch opens after the first answer).
        for index in 0..<25 where calls.withLock({ $0 }) < 2 {
            try Data().write(to: folder.appending(path: "change-\(index)"))
            try await until(seconds: 0.2) { calls.withLock { $0 } >= 2 }
        }
        try #require(calls.withLock { $0 } == 2, "setup: no folder change reached a check")
        // Another change while the first change's check is out: its check is asked behind it.
        try Data().write(to: folder.appending(path: "after"))
        try await until(seconds: 0.2) { mapping.visibleTurn(tab) != nil }
        #expect(mapping.visibleTurn(tab) == nil, "the watch opened while an earlier check was still out")

        gate.signal()
        try await until(seconds: 5) { mapping.visibleTurn(tab) != nil }
        #expect(mapping.visibleTurn(tab) != nil, "the late check's answer undid the later one: the socket was never watched")
        #expect(calls.withLock { $0 } >= 3)

        // The chat's next states, in order: its newest (read) is what stays.
        acpmux.push(AgentChatDoneDotTests.summary("s1", turn: "t2", unread: true))
        acpmux.push(AgentChatDoneDotTests.summary("s1", turn: "t3", unread: false))
        try await until(seconds: 5) { mapping.visibleTurn(tab) == nil }
        #expect(mapping.visibleTurn(tab) == nil, "the chat's states did not end on its newest")
        withExtendedLifetime((acpmux, feed)) {}
    }

    /// Waits up to `seconds` for `done`.
    private func until(seconds: Double, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1_000))
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }
}
