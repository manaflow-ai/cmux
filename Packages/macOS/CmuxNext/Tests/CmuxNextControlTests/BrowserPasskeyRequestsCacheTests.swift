@testable import CmuxNextControl
import Testing

struct BrowserPasskeyRequestsCacheTests {
    private final class StubHost: BrowserPasskeyHost {
        let inFront: Bool

        init(inFront: Bool) {
            self.inFront = inFront
        }

        @MainActor func isInFront(tabID: String) async -> Bool { inFront }
        @MainActor func reveal(tabID: String) async throws {}
        @MainActor func handOver(tabID: String, during trigger: @Sendable () async throws -> Void) async throws {
            try await trigger()
        }
        @MainActor func post(_ request: BrowserPasskeyRequest) async {}
        @MainActor func withdraw(_ id: String) async {}
    }

    @Test func outcomeCacheEvictsOldestInFifoOrderAndAnswersStatusInConstantTime() async throws {
        let host = StubHost(inFront: true)
        let start = ContinuousClock().now
        let requests = BrowserPasskeyRequests(host: host, ttl: .seconds(60), now: { start })

        var ids: [String] = []
        for i in 0..<70 {
            let raised = try await requests.raise(tabID: "tab-\(i)", agent: "Chief", site: "example.com") {}
            #expect(raised.status == .triggered)
            ids.append(raised.id)
        }

        // First 6 outcomes (0..<6) were evicted past outcomeLimit (64); newest 64 remain cached.
        for i in 0..<6 {
            #expect(await requests.status(ids[i]) == .unknown)
        }
        for i in 6..<70 {
            #expect(await requests.status(ids[i]) == .triggered)
        }
    }

    @Test func raiseReplacesPendingTabAndAnswerTransitionsOutcome() async throws {
        let host = StubHost(inFront: false)
        let start = ContinuousClock().now
        let requests = BrowserPasskeyRequests(host: host, ttl: .seconds(60), now: { start })

        let first = try await requests.raise(tabID: "tab-1", agent: "Chief", site: "example.com") {}
        #expect(first.status == .pending)
        #expect(await requests.status(first.id) == .pending)

        // Raising again on the same tab replaces the earlier pending request.
        let second = try await requests.raise(tabID: "tab-1", agent: "Chief", site: "example.com") {}
        #expect(second.status == .pending)
        #expect(await requests.status(first.id) == .unknown)
        #expect(await requests.status(second.id) == .pending)

        let answered = try await requests.answer(second.id)
        #expect(answered == .triggered)
        #expect(await requests.status(second.id) == .triggered)
    }
}
