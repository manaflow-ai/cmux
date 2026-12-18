import Foundation
import Testing
@testable import CmuxMobileAgentChat

@MainActor @Suite struct AgentRaceTests {
    final class Source: AgentSessionSource {
        let summary = AgentSessionSummary(id: "parent", name: "Parent", harness: "codex", agentName: "Codex", cwd: "/repo", workspaceTitle: "w", macName: "Mac")
        var listed: [AgentModelRace] = []
        var failure = false
        var onList: (() async -> Void)?
        var listCount = 0
        var activeLists = 0
        var maxActiveLists = 0
        var finishRaceEvents = false
        var starts: [(String, [AgentRaceTarget], AgentRaceTarget)] = []
        var cancellations: [String] = []
        var changed: AsyncStream<AgentRaceEvent>.Continuation?
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
        func send(_ intent: AgentClientIntent) {}
        func races() async throws -> [AgentModelRace] {
            listCount += 1
            activeLists += 1
            maxActiveLists = max(maxActiveLists, activeLists)
            defer { activeLists -= 1 }
            let snapshot = listed
            await onList?()
            if failure { throw AgentFeatureUnavailable("offline") }
            return snapshot
        }
        func startRace(prompt: String, candidates: [AgentRaceTarget], reviewer: AgentRaceTarget) async throws -> AgentModelRace {
            if failure { throw AgentFeatureUnavailable("start refused") }
            starts.append((prompt, candidates, reviewer))
            return try AgentRaceTests.race()
        }
        func cancelRace(_ id: String) async throws -> AgentModelRace {
            cancellations.append(id)
            if failure { throw AgentFeatureUnavailable("cancel refused") }
            var race = try AgentRaceTests.race(state: "cancelled", at: 2)
            race.cleanupPending = false
            return race
        }
        func raceEvents() -> AsyncStream<AgentRaceEvent> {
            AsyncStream {
                changed = $0
                if finishRaceEvents { $0.finish() }
            }
        }
    }

    static func race(state: String = "running", at: Double = 1) throws -> AgentModelRace {
        let text = #"""
        {"id":"r1","parent":"parent","prompt":"fix the task","state":"STATE",
        "candidates":[{"id":"a","target":{"harness":"codex","model":"m1"},"sessionId":"child-a","state":"completed","reply":"answer"},
                      {"id":"b","target":{"harness":"claude","model":"m2"},"state":"failed","error":"provider refused"}],
        "winnerId":"a","reason":"verified result","createdAt":1,"updatedAt":AT,
        "futureServerField":true}
        """#.replacingOccurrences(of: "STATE", with: state).replacingOccurrences(of: "AT", with: String(at))
        return try JSONDecoder().decode(AgentModelRace.self, from: Data(text.utf8))
    }

    @Test func wireRecordsKeepRepliesErrorsAndTheWinningSession() throws {
        let race = try Self.race(state: "completed")
        #expect(race.winner?.sessionId == "child-a")
        #expect(race.candidates[1].error == "provider refused")
        #expect(race.candidates[1].sessionId == nil)
        #expect(race.cleanupPending == nil, "older servers omit cleanupPending")
        #expect(!race.isActive)
        #expect(try Self.race(state: "reviewing").isActive)
    }

    @Test func failedRacesCanStopRetainedChildrenWithoutBeingMarkedActive() async throws {
        let source = Source()
        let model = AgentRaceStore(source: source)
        let failed = try Self.race(state: "failed")
        #expect(!failed.isActive)
        #expect(failed.canCancel)
        #expect(try Self.race().canCancel)
        #expect(try Self.race(state: "reviewing").canCancel)
        #expect(try !Self.race(state: "completed").canCancel)
        #expect(try !Self.race(state: "cancelled").canCancel)
        model.receive(failed)
        await model.cancel(failed.id)
        #expect(source.cancellations == [failed.id])
        #expect(model.races.first?.state == "cancelled")
    }

    @Test func cancelledRaceRetainsCleanupRetryAfterAnErrorUntilCleanupSucceeds() async throws {
        let source = Source()
        let model = AgentRaceStore(source: source)
        var pending = try Self.race(state: "cancelled")
        pending.cleanupPending = true
        // Decode the server's new field as well as preserving old-wire compatibility above.
        pending = try JSONDecoder().decode(AgentModelRace.self, from: JSONEncoder().encode(pending))
        #expect(!pending.isActive)
        #expect(pending.needsCleanupRetry)
        #expect(pending.canCancel)
        model.receive(pending)
        source.failure = true
        await model.cancel(pending.id)
        #expect(model.error != nil)
        #expect(!model.busy)
        #expect(model.races.first?.needsCleanupRetry == true)
        source.failure = false
        await model.cancel(pending.id)
        #expect(source.cancellations == [pending.id, pending.id])
        #expect(model.error == nil)
        #expect(!model.busy)
        #expect(model.races.first?.state == "cancelled")
        #expect(model.races.first?.cleanupPending == false)
        #expect(model.races.first?.canCancel == false)
    }

    @Test func launchForwardsTaskModelsAndReviewerWithoutChangingTheirSettings() async throws {
        let source = Source()
        let model = AgentRaceStore(source: source)
        let candidates = [AgentRaceTarget(harness: "codex", model: "m1", effort: "high"), AgentRaceTarget(harness: "claude", model: "m2")]
        let reviewer = AgentRaceTarget(harness: "codex", model: "reviewer")
        #expect(await model.start(prompt: "task", candidates: candidates, reviewer: reviewer) == "r1")
        let request = try #require(source.starts.first)
        #expect(request.0 == "task")
        #expect(request.1 == candidates)
        #expect(request.2 == reviewer)
        #expect(model.races.count == 1)
        #expect(!model.busy)
    }

    @Test func anOlderListCannotOverwriteLiveCompletion() async throws {
        let source = Source()
        source.listed = [try Self.race()]
        let model = AgentRaceStore(source: source)
        let completed = try Self.race(state: "completed", at: 3)
        source.onList = { model.receive(completed) }
        await model.refresh()
        #expect(model.races.first?.state == "completed")
        model.receive(try Self.race(state: "running", at: 2))
        #expect(model.races.first?.state == "completed")
    }

    @Test func reconciliationRemovesDeletedRacesButKeepsNewLiveOnes() async throws {
        let source = Source()
        let model = AgentRaceStore(source: source)
        model.receive(try Self.race())
        await model.refresh()
        #expect(model.races.isEmpty)
        let added = try Self.race(at: 4)
        source.onList = { model.receive(added) }
        await model.refresh()
        #expect(model.races.first?.updatedAt == 4)
        let completed = try Self.race(state: "completed", at: 5)
        source.onList = { model.receive(completed) }
        await model.refresh()
        #expect(model.races.first?.state == "completed")
    }

    @Test func anEqualTimestampListReconcilesAMissedCompletion() async throws {
        let source = Source()
        let model = AgentRaceStore(source: source)
        model.receive(try Self.race())
        source.listed = [try Self.race(state: "completed")]
        await model.refresh()
        #expect(model.races.first?.state == "completed")
    }

    @Test func anEqualTimestampLiveCompletionSurvivesAnInflightList() async throws {
        let source = Source()
        source.listed = [try Self.race()]
        let model = AgentRaceStore(source: source)
        model.receive(try Self.race())
        let completed = try Self.race(state: "completed")
        source.onList = { model.receive(completed) }
        await model.refresh()
        #expect(model.races.first?.state == "completed")
    }

    @Test func observationConsumesLiveCompletionDuringItsInitialList() async throws {
        let source = Source()
        source.listed = [try Self.race()]
        let release = AsyncStream<Void>.makeStream()
        source.onList = { for await _ in release.stream { break } }
        let model = AgentRaceStore(source: source)
        let observer = Task { await model.observe() }
        defer {
            release.continuation.finish()
            source.changed?.finish()
            observer.cancel()
        }
        try await until { source.listCount == 1 }
        source.changed?.yield(.changed(try Self.race(state: "completed")))
        try await until { model.races.first?.state == "completed" }
        #expect(model.loading)
        source.changed?.finish()
        release.continuation.finish()
        await observer.value
        #expect(model.races.first?.state == "completed")
        #expect(!model.loading)
    }

    @Test func observationConsumesLiveCompletionAndCoalescesRefreshNoticesDuringAList() async throws {
        let source = Source()
        source.listed = [try Self.race()]
        let release = AsyncStream<Void>.makeStream()
        source.onList = {
            if source.listCount == 2 { for await _ in release.stream { break } }
        }
        let model = AgentRaceStore(source: source)
        let observer = Task { await model.observe() }
        defer {
            release.continuation.finish()
            source.changed?.finish()
            observer.cancel()
        }
        try await until { source.listCount == 1 && source.activeLists == 0 }
        source.changed?.yield(.refresh)
        try await until { source.listCount == 2 }
        for _ in 0..<20 { source.changed?.yield(.refresh) }
        source.changed?.yield(.changed(try Self.race(state: "completed")))
        try await until { model.races.first?.state == "completed" }
        #expect(source.activeLists == 1)
        source.listed = [try Self.race(state: "completed")]
        source.changed?.finish()
        release.continuation.finish()
        await observer.value
        #expect(model.races.first?.state == "completed")
        #expect(source.listCount == 3)
        #expect(source.maxActiveLists == 1)
    }

    @Test func anAlreadyFinishedEventStreamStillReadsItsInitialList() async throws {
        let source = Source()
        source.listed = [try Self.race(state: "completed")]
        source.finishRaceEvents = true
        let model = AgentRaceStore(source: source)
        await model.observe()
        #expect(source.listCount == 1)
        #expect(model.races.first?.state == "completed")
    }

    @Test func cancellingObservationCancelsItsSuspendedReadAndEventConsumer() async throws {
        let source = Source()
        source.listed = [try Self.race()]
        let release = AsyncStream<Void>.makeStream()
        source.onList = { for await _ in release.stream { break } }
        let model = AgentRaceStore(source: source)
        let observer = Task { await model.observe() }
        defer {
            release.continuation.finish()
            source.changed?.finish()
            observer.cancel()
        }
        try await until { source.activeLists == 1 }
        observer.cancel()
        await observer.value
        #expect(source.activeLists == 0)
        #expect(!model.loading)
        #expect(model.races.isEmpty)
        #expect(model.error == nil)
        let events = try #require(source.changed)
        guard case .terminated = events.yield(.refresh) else {
            Issue.record("The cancelled observer kept its event consumer alive")
            return
        }
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test func errorsRemainRetryableAndFreshDataClearsThem() async throws {
        let source = Source()
        let model = AgentRaceStore(source: source)
        source.failure = true
        await model.refresh()
        #expect(model.error != nil)
        source.failure = false
        source.listed = [try Self.race()]
        await model.refresh()
        #expect(model.error == nil)
        source.failure = true
        await model.cancel("r1")
        #expect(model.error != nil)
        #expect(model.races.first?.state == "running")
        source.failure = false
        await model.cancel("r1")
        #expect(source.cancellations == ["r1", "r1"])
        #expect(model.races.first?.state == "cancelled")
        #expect(model.error == nil)
    }
}
