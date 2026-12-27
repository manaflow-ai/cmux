import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextCloud

private final class CoalesceGate: Sendable {
    private struct State: Sendable {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func wait() async {
        await withCheckedContinuation { continuation in
            let openNow: Bool = state.withLock { state in
                if state.opened { return true }
                state.waiters.append(continuation)
                return false
            }
            if openNow { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.opened = true
            let pending = state.waiters
            state.waiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume() }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct InstallReadCoalescerTests {
    private static func makeKey(path: String = "v1/read", body: String = #"{"op":"chief.list"}"#) -> InstallReadCoalescer.Key {
        InstallReadCoalescer.Key(
            binaryPath: "/usr/local/bin/cmux",
            baseURL: "https://api.cmux.dev",
            path: path,
            json: Data(body.utf8),
            bearer: "tok",
            headers: ["x-cmux-team": "team_1"],
            attempt: 15
        )
    }

    @Test func isCoalescableReadMatchesOnlyReadEndpoints() {
        #expect(InstallHTTPTransport.isCoalescableRead("v1/read"))
        #expect(InstallHTTPTransport.isCoalescableRead("/v1/read/"))
        #expect(InstallHTTPTransport.isCoalescableRead("owner/v1/read"))
        #expect(!InstallHTTPTransport.isCoalescableRead("v1/ops"))
        #expect(!InstallHTTPTransport.isCoalescableRead("/v1/ops"))
        #expect(!InstallHTTPTransport.isCoalescableRead("v1/auth/challenge"))
        #expect(!InstallHTTPTransport.isCoalescableRead("v1/auth/exchange"))
        #expect(!InstallHTTPTransport.isCoalescableRead(""))
    }

    @Test func coalescesConcurrentIdenticalReadsIntoOneExecutionAndDoesNotCacheAcrossSequentialCalls() async throws {
        let coalescer = InstallReadCoalescer()
        let key = Self.makeKey()
        let calls = Mutex(0)
        let started = CoalesceGate()
        let release = CoalesceGate()

        let concurrent = (0..<4).map { _ in
            Task {
                try await coalescer.run(key: key) {
                    let n = calls.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    started.open()
                    await release.wait()
                    return InstallReadCoalescer.Reply(status: 200, body: Data("reply-\(n)".utf8), resent: false)
                }
            }
        }
        await started.wait()
        while coalescer.waiterCount < 4 { await Task.yield() }
        release.open()

        for task in concurrent {
            let reply = try await task.value
            #expect(reply == InstallReadCoalescer.Reply(status: 200, body: Data("reply-1".utf8), resent: false))
        }
        #expect(calls.withLock { $0 } == 1)

        // A subsequent sequential call executes fresh (no cross-request caching).
        let second = try await coalescer.run(key: key) {
            let n = calls.withLock { count -> Int in
                count += 1
                return count
            }
            return InstallReadCoalescer.Reply(status: 200, body: Data("reply-\(n)".utf8), resent: false)
        }
        #expect(second.body == Data("reply-2".utf8))
        #expect(calls.withLock { $0 } == 2)
    }

    @Test func cancellingOneWaiterKeepsSharedFlightAliveForOtherWaiter() async throws {
        let coalescer = InstallReadCoalescer()
        let key = Self.makeKey()
        let started = CoalesceGate()
        let release = CoalesceGate()

        let first = Task {
            try await coalescer.run(key: key) {
                started.open()
                await release.wait()
                try Task.checkCancellation()
                return InstallReadCoalescer.Reply(status: 200, body: Data("ok".utf8), resent: false)
            }
        }
        await started.wait()

        let second = Task {
            try await coalescer.run(key: key) {
                Issue.record("second waiter should have joined the in-flight request")
                return InstallReadCoalescer.Reply(status: 500, body: Data(), resent: false)
            }
        }
        while coalescer.waiterCount < 2 { await Task.yield() }
        first.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await first.value
        }

        release.open()
        let reply = try await second.value
        #expect(reply.status == 200)
        #expect(reply.body == Data("ok".utf8))
    }

    @Test func cancellingLastWaiterCancelsUnderlyingFlight() async throws {
        let coalescer = InstallReadCoalescer()
        let key = Self.makeKey()
        let started = CoalesceGate()
        let cancelled = CoalesceGate()

        let waiter = Task {
            try await coalescer.run(key: key) {
                try await withTaskCancellationHandler {
                    started.open()
                    try await Task.sleep(for: .seconds(60))
                    return InstallReadCoalescer.Reply(status: 200, body: Data(), resent: false)
                } onCancel: {
                    cancelled.open()
                }
            }
        }
        await started.wait()
        waiter.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await waiter.value
        }
        await cancelled.wait()
    }
}
