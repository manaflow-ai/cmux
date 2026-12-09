import CmuxNextCloud
import CmuxNextWakeups
import CmuxNextWakeupsTestSupport
import CryptoKit
import Foundation
import os
import Testing

@Suite struct MacHardwareAttestTests {
    private struct StubDevice: HardwareAttestDevice {
        var isAppAttestSupported: Bool = false
        var dcToken: Result<Data, HardwareAttestDeviceError> = .success(Data("dc-token-bytes".utf8))
        var keyID: Result<String, HardwareAttestDeviceError> = .success("key-id-1")
        var attestation: Result<Data, HardwareAttestDeviceError> = .success(Data("attest-cbor-bytes".utf8))
        var onAttestKey: (@Sendable (String, Data) -> Void)? = nil

        func generateKey() async throws -> String { try keyID.get() }
        func attestKey(_ keyID: String, clientDataHash: Data) async throws -> Data {
            onAttestKey?(keyID, clientDataHash)
            return try attestation.get()
        }
        func deviceCheckToken() async throws -> Data { try dcToken.get() }
    }

    private actor RecordingTransport: InstallAuthTransport {
        struct Call: Sendable {
            var path: String
            var bearer: String?
            var headers: [String: String]
            var json: [String: String]
        }
        var calls: [Call] = []
        var handler: @Sendable (String, [String: String], String?, Int) async throws -> (Int, Data)

        init(handler: @escaping @Sendable (String, [String: String], String?, Int) async throws -> (Int, Data)) {
            self.handler = handler
        }

        func post(_ path: String, json: Data, bearer: String?, headers: [String: String]) async throws -> (status: Int, body: Data) {
            let parsed = (try? JSONSerialization.jsonObject(with: json) as? [String: String]) ?? [:]
            let index = calls.count
            calls.append(Call(path: path, bearer: bearer, headers: headers, json: parsed))
            return try await handler(path, parsed, bearer, index)
        }
    }

    @Test func deviceCheckAttestsAndCachesPerScope() async {
        let nowBox = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let transport = RecordingTransport { path, _, _, _ in
            if path == "/v1/inference/device/challenge" {
                return (200, Data(#"{"challenge":"chal-1","expires_at":1800000300000}"#.utf8))
            }
            return (200, Data(#"{"verified":true,"method":"devicecheck","hardware_blocked":false}"#.utf8))
        }
        let attest = MacHardwareAttest(
            device: StubDevice(isAppAttestSupported: false),
            transport: transport,
            requestHeaders: ["x-cmux-client-version": "1.2.3", "X-Cmux-Build-Space": "dev-tag"],
            clock: { nowBox.withLock { $0 } },
            refreshInterval: 3600
        )

        let first = await attest.ensureVerified(scope: "https://platform.test\u{0}user_1", installToken: { "tok-1" })
        #expect(first == .verified(method: "devicecheck"))
        let calls = await transport.calls
        #expect(calls.map(\.path) == ["/v1/inference/device/challenge", "/v1/inference/device/attest"])
        #expect(calls[0].bearer == "tok-1")
        #expect(calls[0].headers == ["x-cmux-client-version": "1.2.3", "X-Cmux-Build-Space": "dev-tag"])
        #expect(calls[1].headers == ["x-cmux-client-version": "1.2.3", "X-Cmux-Build-Space": "dev-tag"])
        #expect(calls[1].json["challenge"] == "chal-1")
        #expect(calls[1].json["device_token"] == Data("dc-token-bytes".utf8).base64EncodedString())
        #expect(calls[1].json["key_id"] == nil)

        // Cached within refreshInterval: no extra HTTP requests.
        let second = await attest.ensureVerified(scope: "https://platform.test\u{0}user_1", installToken: { "tok-1" })
        #expect(second == .cached)
        #expect(await transport.calls.count == 2)

        // After refreshInterval elapses, re-attests cleanly.
        nowBox.withLock { $0 = $0.addingTimeInterval(3601) }
        let third = await attest.ensureVerified(scope: "https://platform.test\u{0}user_1", installToken: { "tok-2" })
        #expect(third == .verified(method: "devicecheck"))
        #expect(await transport.calls.count == 4)
    }

    @Test func attachesAppAttestWhenSupportedAndFallsBackWhenAttestFails() async {
        let recordedHash = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let transport = RecordingTransport { path, _, _, _ in
            if path == "/v1/inference/device/challenge" {
                return (200, Data(#"{"challenge":"chal-aa","expires_at":1800000300000}"#.utf8))
            }
            return (200, Data(#"{"verified":true,"method":"app_attest+devicecheck","hardware_blocked":false}"#.utf8))
        }
        let attest = MacHardwareAttest(
            device: StubDevice(
                isAppAttestSupported: true,
                onAttestKey: { _, hash in recordedHash.withLock { $0 = hash } }
            ),
            transport: transport
        )
        let res = await attest.ensureVerified(scope: "s1", installToken: { "tok" })
        #expect(res == .verified(method: "app_attest+devicecheck"))
        #expect(recordedHash.withLock { $0 } == Data(SHA256.hash(data: Data("chal-aa".utf8))))
        let submit = await transport.calls.last
        #expect(submit?.json["key_id"] == "key-id-1")
        #expect(submit?.json["attestation"] == Data("attest-cbor-bytes".utf8).base64EncodedString())

        // If App Attest fails (e.g. profile lacks appattest entitlement), still submits DeviceCheck token.
        let fallbackTransport = RecordingTransport { path, _, _, _ in
            if path == "/v1/inference/device/challenge" {
                return (200, Data(#"{"challenge":"chal-fb","expires_at":1800000300000}"#.utf8))
            }
            return (200, Data(#"{"verified":true,"method":"devicecheck","hardware_blocked":false}"#.utf8))
        }
        let fallback = MacHardwareAttest(
            device: StubDevice(isAppAttestSupported: true, attestation: .failure(.failed)),
            transport: fallbackTransport
        )
        let fbRes = await fallback.ensureVerified(scope: "s2", installToken: { "tok" })
        #expect(fbRes == .verified(method: "devicecheck"))
        let fbSubmit = await fallbackTransport.calls.last
        #expect(fbSubmit?.json["key_id"] == nil)
        #expect(fbSubmit?.json["device_token"] == Data("dc-token-bytes".utf8).base64EncodedString())
    }

    @Test func handlesDisabledExpiryUnsupportedCachingAndBlockedCleanly() async {
        let nowBox = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
        let offCalls = OSAllocatedUnfairLock(initialState: 0)
        let offTransport = RecordingTransport { path, _, _, _ in
            let n = offCalls.withLock { c -> Int in c += 1; return c }
            if n == 1 { return (404, Data(#"{"error":{"code":"inference.not_found"}}"#.utf8)) }
            if path == "/v1/inference/device/challenge" {
                return (200, Data(#"{"challenge":"chal-re","expires_at":1800000300000}"#.utf8))
            }
            return (200, Data(#"{"verified":true,"method":"devicecheck"}"#.utf8))
        }
        let offAttest = MacHardwareAttest(
            device: StubDevice(),
            transport: offTransport,
            clock: { nowBox.withLock { $0 } },
            disabledRetryInterval: 300
        )
        #expect(await offAttest.ensureVerified(scope: "s", installToken: { "t" }) == .disabled)
        #expect(await offAttest.ensureVerified(scope: "s", installToken: { "t" }) == .disabled)
        #expect(await offTransport.calls.count == 1)
        // After disabledRetryInterval elapses, retries cleanly.
        nowBox.withLock { $0 = $0.addingTimeInterval(301) }
        #expect(await offAttest.ensureVerified(scope: "s", installToken: { "t" }) == .verified(method: "devicecheck"))
        #expect(await offTransport.calls.count == 3)

        // Unsupported is cached for the process lifetime so wakes do not spam /challenge.
        let unsupTransport = RecordingTransport { _, _, _, _ in (200, Data(#"{"challenge":"c","expires_at":1800000300000}"#.utf8)) }
        let unsupAttest = MacHardwareAttest(device: StubDevice(dcToken: .failure(.unsupported)), transport: unsupTransport)
        #expect(await unsupAttest.ensureVerified(scope: "s", installToken: { "t" }) == .unsupported)
        #expect(await unsupAttest.ensureVerified(scope: "s", installToken: { "t" }) == .unsupported)
        #expect(await unsupTransport.calls.count == 1)

        let blockedTransport = RecordingTransport { path, _, _, _ in
            if path == "/v1/inference/device/challenge" {
                return (200, Data(#"{"challenge":"c","expires_at":1800000300000}"#.utf8))
            }
            return (403, Data(#"{"error":{"code":"inference.device.blocked","message":"blocked"}}"#.utf8))
        }
        let blockedAttest = MacHardwareAttest(device: StubDevice(), transport: blockedTransport)
        #expect(await blockedAttest.ensureVerified(scope: "s", installToken: { "t" }) == .blocked)
    }

    @Test func retriesOnceOnExpiredChallengeAndFailsIfRejectedTwice() async {
        let challengeCounter = OSAllocatedUnfairLock(initialState: 0)
        let recoveringTransport = RecordingTransport { path, json, _, _ in
            if path == "/v1/inference/device/challenge" {
                let n = challengeCounter.withLock { count -> Int in count += 1; return count }
                return (200, Data(#"{"challenge":"chal-\#(n)","expires_at":1800000300000}"#.utf8))
            }
            if json["challenge"] == "chal-1" {
                return (403, Data(#"{"error":{"code":"inference.device.challenge","message":"expired"}}"#.utf8))
            }
            return (200, Data(#"{"verified":true,"method":"devicecheck","hardware_blocked":false}"#.utf8))
        }
        let recovering = MacHardwareAttest(device: StubDevice(), transport: recoveringTransport)
        let recovered = await recovering.ensureVerified(scope: "s-recover", installToken: { "tok" })
        #expect(recovered == .verified(method: "devicecheck"))
        let calls = await recoveringTransport.calls
        #expect(calls.map(\.path) == [
            "/v1/inference/device/challenge",
            "/v1/inference/device/attest",
            "/v1/inference/device/challenge",
            "/v1/inference/device/attest",
        ])
        #expect(calls[1].json["challenge"] == "chal-1")
        #expect(calls[3].json["challenge"] == "chal-2")

        // If the server rejects the refreshed challenge too, stops after the single retry.
        let failingTransport = RecordingTransport { path, _, _, _ in
            if path == "/v1/inference/device/challenge" {
                return (200, Data(#"{"challenge":"chal-always-bad","expires_at":1800000300000}"#.utf8))
            }
            return (403, Data(#"{"error":{"code":"inference.device.challenge","message":"expired"}}"#.utf8))
        }
        let failing = MacHardwareAttest(device: StubDevice(), transport: failingTransport)
        let failed = await failing.ensureVerified(scope: "s-fail", installToken: { "tok" })
        #expect(failed == .failed("inference.device.challenge", retryable: false))
        #expect(!failed.isRetryable)
        #expect(await failingTransport.calls.count == 4)
    }

    @Test func retriesTransientHTTPStatusesIncludingJsonCoded503And429And401OnAttest() async throws {
        let retryClock = ManualClock()
        let tokenAttempts = OSAllocatedUnfairLock(initialState: 0)
        let unauthorizedCount = OSAllocatedUnfairLock(initialState: 0)
        let challengeAttempts = OSAllocatedUnfairLock(initialState: 0)
        let attestAttempts = OSAllocatedUnfairLock(initialState: 0)

        let transport = RecordingTransport { path, _, _, _ in
            if path == "/v1/inference/device/challenge" {
                let n = challengeAttempts.withLock { c -> Int in c += 1; return c }
                if n == 1 { throw URLError(.notConnectedToInternet) }
                if n == 2 { return (401, Data(#"{"error":{"code":"auth.unauthorized"}}"#.utf8)) }
                if n == 3 { return (503, Data(#"{"error":{"code":"inference.unavailable"}}"#.utf8)) }
                if n == 4 { return (429, Data(#"{"error":{"code":"inference.rate_limited"}}"#.utf8)) }
                return (200, Data(#"{"challenge":"chal-ok","expires_at":1800000300000}"#.utf8))
            }
            let m = attestAttempts.withLock { c -> Int in c += 1; return c }
            if m == 1 { return (401, Data(#"{"error":{"code":"auth.unauthorized"}}"#.utf8)) }
            if m == 2 { return (503, Data(#"{"error":{"code":"inference.unavailable"}}"#.utf8)) }
            return (200, Data(#"{"verified":true,"method":"devicecheck","hardware_blocked":false}"#.utf8))
        }

        let attest = MacHardwareAttest(
            device: StubDevice(),
            transport: transport,
            onUnauthorized: { unauthorizedCount.withLock { $0 += 1 } }
        )

        let task = Task {
            await attest.ensureVerifiedWithRetry(
                scope: "s-retry",
                maxAttempts: 8,
                backoff: Backoff(initial: .seconds(1), maximum: .seconds(4), jitter: 0),
                clock: retryClock,
                installToken: {
                    let n = tokenAttempts.withLock { c -> Int in c += 1; return c }
                    if n == 1 { throw MacInstallIdentity.Failure.signedOut }
                    return "tok-\(n)"
                }
            )
        }

        // 7 transient failures before attempt 8 succeeds:
        // 1: signedOut, 2: transport, 3: challenge 401, 4: challenge 503 (inference.unavailable),
        // 5: challenge 429 (json code), 6: attest 401, 7: attest 503 (inference.unavailable), 8: 200 ok.
        for delay in [Duration.seconds(1), .seconds(2), .seconds(4), .seconds(4), .seconds(4), .seconds(4), .seconds(4)] {
            try await retryClock.waitForSleeper()
            retryClock.advance(by: delay)
        }

        let outcome = await task.value
        #expect(outcome == .verified(method: "devicecheck"))
        #expect(unauthorizedCount.withLock { $0 } == 2)
        #expect(tokenAttempts.withLock { $0 } == 8)
        let calls = await transport.calls
        #expect(calls.last?.bearer == "tok-8")
    }

    @Test func doesNotRetryPermanentRejection() async {
        let retryClock = ManualClock()
        let transport = RecordingTransport { path, _, _, _ in
            if path == "/v1/inference/device/challenge" {
                return (200, Data(#"{"challenge":"chal-perm","expires_at":1800000300000}"#.utf8))
            }
            return (403, Data(#"{"error":{"code":"inference.device.invalid"}}"#.utf8))
        }
        let attest = MacHardwareAttest(device: StubDevice(), transport: transport)
        let outcome = await attest.ensureVerifiedWithRetry(
            scope: "s-perm",
            maxAttempts: 5,
            backoff: Backoff(initial: .seconds(1), maximum: .seconds(4), jitter: 0),
            clock: retryClock,
            installToken: { "tok" }
        )
        #expect(outcome == .failed("inference.device.invalid", retryable: false))
        #expect(await transport.calls.count == 2)
        #expect(retryClock.sleeperCount == 0)
    }

    @Test func resetDuringAttestPreventsStaleCacheAndStale401Invalidation() async {
        let enteredAttest = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let releaseAttest = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let unauthorizedCount = OSAllocatedUnfairLock(initialState: 0)
        let attestCalls = OSAllocatedUnfairLock(initialState: 0)

        let transport = RecordingTransport { path, _, _, _ in
            if path == "/v1/inference/device/challenge" {
                return (200, Data(#"{"challenge":"chal-1","expires_at":1800000300000}"#.utf8))
            }
            let n = attestCalls.withLock { c -> Int in c += 1; return c }
            if n == 1 {
                enteredAttest.continuation.yield(())
                for await _ in releaseAttest.stream { break }
                // Stale 401 returning after reset() must NOT invalidate the new session's install token.
                return (401, Data(#"{"error":{"code":"auth.unauthorized"}}"#.utf8))
            }
            return (200, Data(#"{"verified":true,"method":"devicecheck","hardware_blocked":false}"#.utf8))
        }

        let attest = MacHardwareAttest(
            device: StubDevice(),
            transport: transport,
            onUnauthorized: { unauthorizedCount.withLock { $0 += 1 } }
        )

        let firstTask = Task {
            await attest.ensureVerified(scope: "s-reset", installToken: { "tok-old" })
        }
        for await _ in enteredAttest.stream { break }
        await attest.reset()
        releaseAttest.continuation.yield(())
        releaseAttest.continuation.finish()

        #expect(await firstTask.value == .failed("cancelled"))
        #expect(unauthorizedCount.withLock { $0 } == 0)

        let secondOutcome = await attest.ensureVerified(scope: "s-reset", installToken: { "tok-new" })
        #expect(secondOutcome == .verified(method: "devicecheck"))
        #expect(unauthorizedCount.withLock { $0 } == 0)
    }

    @Test func coalescesConcurrentWaitersAndCancelsInFlightOnlyWhenLastWaiterCancels() async {
        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let release = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let transportCancelled = OSAllocatedUnfairLock(initialState: false)
        let transport = RecordingTransport { path, _, _, _ in
            if path == "/v1/inference/device/challenge" {
                entered.continuation.yield(())
                await withTaskCancellationHandler {
                    for await _ in release.stream { break }
                } onCancel: {
                    transportCancelled.withLock { $0 = true }
                }
                return (200, Data(#"{"challenge":"chal-shared","expires_at":1800000300000}"#.utf8))
            }
            return (200, Data(#"{"verified":true,"method":"devicecheck"}"#.utf8))
        }
        let attest = MacHardwareAttest(device: StubDevice(), transport: transport)

        let waiter1 = Task { await attest.ensureVerified(scope: "s-coal", installToken: { "tok" }) }
        for await _ in entered.stream { break }
        let waiter2 = Task { await attest.ensureVerified(scope: "s-coal", installToken: { "tok" }) }
        await Task.yield()

        // Cancelling waiter1 returns cancelled for waiter1 without cancelling the shared in-flight request for waiter2.
        waiter1.cancel()
        #expect(await waiter1.value == .failed("cancelled"))
        #expect(!transportCancelled.withLock { $0 })

        release.continuation.yield(())
        release.continuation.finish()
        #expect(await waiter2.value == .verified(method: "devicecheck"))
        #expect(await transport.calls.count == 2)

        // Cancelling the sole waiter cancels the underlying transport task immediately.
        let entered2 = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancelled2 = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancelTransport = RecordingTransport { _, _, _, _ in
            entered2.continuation.yield(())
            try await withTaskCancellationHandler {
                try await Task.sleep(for: .seconds(60))
            } onCancel: {
                cancelled2.continuation.yield(())
            }
            return (200, Data())
        }
        let attest2 = MacHardwareAttest(device: StubDevice(), transport: cancelTransport)
        let soleWaiter = Task { await attest2.ensureVerified(scope: "s-cancel", installToken: { "tok" }) }
        for await _ in entered2.stream { break }
        soleWaiter.cancel()
        for await _ in cancelled2.stream { break }
        #expect(await soleWaiter.value == .failed("cancelled"))
    }
}
