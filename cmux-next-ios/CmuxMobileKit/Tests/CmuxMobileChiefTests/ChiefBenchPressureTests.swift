#if os(iOS) && DEBUG
import CmuxConversationCore
import Foundation
import Testing
@testable import CmuxMobileChief

/// The bench Chief under pressure (`CMUX_MOBILE_CHIEF_BENCH=...,pressure=1`): it sends by itself, so the conversation can be tried by hand on a phone, where nothing outside the app
/// can drive the bench. It has to stay the Chief the tab shows for the whole launch: a signed-in
/// phone's Mac link and Cloud Chief would otherwise replace it within a second.
@Suite @MainActor struct ChiefBenchPressureTests {
    @Test func aLevelSetsTheStreamsAndTheBursts() throws {
        let plain = try #require(ChiefBenchConfig("history=20000"))
        #expect(!plain.hasPressure)

        // The level a person tries by hand: one reply at a time, with a rest between replies.
        let lively = try #require(ChiefBenchConfig("history=20000,pressure=1"))
        #expect(lively.hasPressure)
        #expect(lively.history == 20_000)
        #expect(lively.pressureStreams == 1)
        #expect(lively.pressureRestMs == 4_000)
        #expect(lively.pressureBurst == 1)

        let bulk = try #require(ChiefBenchConfig("pressure=3"))
        #expect(bulk.pressureStreams == 4)
        #expect(bulk.pressureBurst == 40)

        // A number changes the level wherever it stands.
        let own = try #require(ChiefBenchConfig("streams=2,pressure=3,burst=0,wps=90,restMs=250"))
        #expect(own.pressureStreams == 2)
        #expect(own.pressureBurst == 0)
        #expect(own.pressureWordsPerSecond == 90)
        #expect(own.pressureRestMs == 250)
        #expect(own.pressureWords == 200)
        #expect(own.hasPressure)

        // Replies vary in length around the level's, the same way every launch.
        let lengths = (0..<40).map { lively.pressureWords(turn: $0) }
        #expect(lengths.min() ?? 0 >= 24)
        #expect(lengths.max() ?? 0 <= 96)
        #expect(Set(lengths).count > 10)

        #expect(try #require(ChiefBenchConfig("pressure=0")).hasPressure == false)
        // Bursts alone are pressure too.
        #expect(try #require(ChiefBenchConfig("burst=5")).hasPressure)
    }

    /// What the device did under pressure is written to a file (`ChiefBenchPressureLog`): on
    /// by default on a phone, off in a simulator (where the bench's runner records), and
    /// `log=` says otherwise.
    @Test func theDeviceLogIsOffInASimulatorUnlessAsked() throws {
        #if targetEnvironment(simulator)
        #expect(try #require(ChiefBenchConfig("pressure=1")).pressureLog == 0)
        #else
        #expect(try #require(ChiefBenchConfig("pressure=1")).pressureLog == 1)
        #endif
        #expect(try #require(ChiefBenchConfig("pressure=1,log=1")).pressureLog == 1)
        #expect(try #require(ChiefBenchConfig("pressure=1,log=2")).pressureLog == 2)
        #expect(try #require(ChiefBenchConfig("log=0,pressure=1")).pressureLog == 0)
        #expect(try #require(ChiefBenchConfig("pressure=1,log=9")).pressureLog == 2)
    }

    @Test func aLinkDoesNotReplaceTheChiefUnderPressure() throws {
        let pressed = ChiefSession(backend: ChiefBenchBackend(config: try #require(ChiefBenchConfig("history=40,pressure=1"))))
        defer { pressed.store.stop(); pressed.backend.close() }
        pressed.use(ChiefOfflineBackend())
        #expect(pressed.backend is ChiefBenchBackend)
        #expect(pressed.holdsBenchPressure)

        // The bench the UI tests drive is replaced as before.
        let driven = ChiefSession(backend: ChiefBenchBackend(config: try #require(ChiefBenchConfig("history=40"))))
        defer { driven.store.stop(); driven.backend.close() }
        #expect(!driven.holdsBenchPressure)
        driven.use(ChiefOfflineBackend())
        #expect(driven.backend is ChiefOfflineBackend)
    }

    @Test func theTabShowsTheChiefUnderPressureOverAReadyCloudChief() throws {
        let cloudChief = CloudChief(id: "agent_01HZZZZZZZZZZZZZZZZZZZZZZZ", displayName: "Chief", isDefault: true,
                                    mainConversation: "conv_dm_1", rev: 1, brainPlace: nil)
        func sources(_ raw: String) throws -> ChiefSources {
            let mac = ChiefSession(backend: ChiefBenchBackend(config: try #require(ChiefBenchConfig(raw))))
            let cloud = ChiefSession(backend: ChiefOfflineBackend())
            let sources = ChiefSources(mac: mac, cloud: cloud,
                                       selection: UserDefaults(suiteName: "ChiefBenchPressureTests.\(UUID().uuidString)") ?? .standard)
            sources.cloudState = .ready(cloudChief)
            return sources
        }

        let pressed = try sources("history=40,pressure=1")
        defer { pressed.mac.store.stop(); pressed.mac.backend.close() }
        #expect(pressed.primary === pressed.mac)
        #expect(pressed.primaryPlace == .mac)
        #expect(pressed.secondary == nil)

        let driven = try sources("history=40")
        defer { driven.mac.store.stop(); driven.mac.backend.close() }
        #expect(driven.primary === driven.cloud)
        #expect(driven.primaryPlace == .cloud)
    }

    /// Awaits what arrives, with no wall-clock deadline: all suites share this process (and this
    /// test the main thread), so a deadline counted from the start ran out under load while the
    /// reply sat in the stream's buffer behind the bursts. A hang is the time limit's to catch.
    @Test(.timeLimit(.minutes(1))) func pressureStreamsRepliesAndBurstsUntilTheConnectionCloses() async throws {
        let config = try #require(ChiefBenchConfig("history=40,streams=1,words=6,wps=4000,restMs=20,burst=3,burstEveryMs=50"))
        let backend = ChiefBenchBackend(config: config)
        var events = backend.events().makeAsyncIterator()

        // Messages past the seeded history: bursts (their seeded ids) and streamed replies.
        var burst = 0
        var replies = 0
        while burst < 6 || replies < 1, let event = await events.next() {
            guard case let .message(message, _) = event, let seq = message.seq, seq > 40 else { continue }
            if message.clientMessageID?.contains("chief-reply") == true { replies += 1 } else { burst += 1 }
        }
        #expect(burst >= 6)
        #expect(replies >= 1)

        // Closed: the stream ends (awaited, not slept for), and nothing more arrives after it, so
        // the conversation's end stays where it is.
        backend.close()
        while await events.next() != nil {}
        let ended = await backend.head()
        try await Task.sleep(for: .milliseconds(400))
        #expect(await backend.head() == ended)
    }
}
#endif
