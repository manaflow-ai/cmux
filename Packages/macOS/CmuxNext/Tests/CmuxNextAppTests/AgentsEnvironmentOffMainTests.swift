@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Darwin
import Foundation
import os
import Testing

/// hang-watch 40be171618 (2026-12-06): a chat header's facts (Toggle Terminal and Chat, `TerminalChatHandler.runsInTerminal`)
/// asked the agents environment on the main thread, and its first ask of a process checked the acpmux file's signature
/// there: `SecStaticCodeCheckValidity` read the file for 2.1-2.2 s on a loaded Mac. A fact reads ``QuitAgents/known(_:)``:
/// it never resolves on the calling thread, and the one resolve it starts runs off the main thread.
@MainActor @Suite(.serialized)
struct AgentsEnvironmentOffMainTests {
    static let acpmux = AcpmuxEnvironment(executable: URL(fileURLWithPath: "/App/bin/acpmux"), home: URL(fileURLWithPath: "/tmp/acpmux home"),
                                          socketPath: "/tmp/acpmux.sock", daemonArguments: [], childEnvironment: [:])

    /// The threads each resolve ran on (true: the main thread).
    final class Asks: Sendable {
        let threads = OSAllocatedUnfairLock(initialState: [Bool]())
        var count: Int { threads.withLock { $0.count } }
        var onMain: Bool { threads.withLock { $0.contains(true) } }
    }

    static func services(answer: AcpmuxEnvironment?, asks: Asks) -> AppServices {
        let services = TerminalChatTests.services()
        let memo = services.agentsEnvironment
        memo.resolved = nil
        memo.warming = nil
        memo.resolve = { _, _ in
            asks.threads.withLock { $0.append(pthread_main_np() != 0) }
            return answer
        }
        return services
    }

    @Test func aFactNeverResolvesOnTheMainThreadAndResolvesOnceOffIt() async {
        let asks = Asks()
        let services = Self.services(answer: Self.acpmux, asks: asks)
        // Not known yet: the fact gets no answer and nothing ran on this (the main) thread.
        #expect(QuitAgents.known(services) == nil)
        #expect(QuitAgents.known(services) == nil)
        #expect(services.agentsEnvironment.resolved == nil, "a fact resolved the environment on the calling thread")
        let warmed = await QuitAgents.warm(services).value
        #expect(warmed?.executable == Self.acpmux.executable)
        #expect(asks.count == 1, "the asks shared one resolve")
        #expect(!asks.onMain, "the resolve ran on the main thread")
        // Known: answered at once, with no other resolve.
        #expect(QuitAgents.known(services)??.executable == Self.acpmux.executable)
        #expect(asks.count == 1)
    }

    // A Mac with no acpmux: known to have none once resolved, and only then do the facts say a chat cannot start a terminal.
    @Test func noAcpmuxIsKnownOnlyOnceResolved() async {
        let asks = Asks()
        let services = Self.services(answer: nil, asks: asks)
        let terminal = TabModel(TabSnapshot(surface: SurfaceID(rawValue: 1)))
        _ = TerminalChatHandler.facts(terminal, services: services)
        _ = TerminalChatHandler.endsAgent(of: terminal, services: services)
        #expect(services.agentsEnvironment.resolved == nil, "the header's facts resolved the environment on the main thread")
        _ = await QuitAgents.warm(services).value
        #expect(QuitAgents.known(services) == .some(nil))
        #expect(asks.count == 1 && !asks.onMain)
    }
}
