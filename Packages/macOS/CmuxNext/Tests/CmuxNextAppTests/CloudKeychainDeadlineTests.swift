@testable import CmuxNextCloud
@testable import CmuxNextCompat
@testable import CmuxNextDaemon
import Foundation
import Testing
@testable import CmuxNextApp

/// A Keychain that never answers (locked, asking for its password, or stuck) no longer holds the machine list:
/// the install key's call answers ``KeychainTimedOut`` within Rust's deadline (`cmux_keychain_bounded`), the
/// credential relay sends Rust's refusal naming the item, and the card reads which item to unlock or allow.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct CloudKeychainDeadlineTests {
    static let service = "com.cmuxterm.app.next.install-key.api.cmux.dev"
    static let account = "install-key-0123456789abcdef"

    /// Rust's refusal for the install key (cmux-cloud-config `keychain::refusal`).
    static let refusal: JSONValue = .object([
        "code": .string("owner.unreachable"),
        "message": .string("the Keychain did not answer for \"\(service)\" (account \(account)) within 10 s: unlock it or allow cmux access"),
        "retryable": .bool(true),
        "details": .object(["keychain": .object([
            "service": .string(service), "account": .string(account), "deadline_seconds": .number(10),
        ])]),
    ])

    /// A call that never answers ends in the refusal from Rust's deadline (10 s), on a thread of Rust's; a call that never
    /// returned would fail the suite's time limit, not hang it.
    @Test func aStalledKeychainCallAnswersTheNamedRefusalWithinTheDeadline() async throws {
        let held = DispatchSemaphore(value: 0)
        defer { held.signal() }
        do {
            _ = try await BoundedKeychain.run(service: Self.service, account: Self.account) { () -> Int32 in
                held.wait()
                return 0
            }
            Issue.record("a call that never answers returned")
        } catch let timedOut as KeychainTimedOut {
            #expect(timedOut.stall == KeychainStall(details: Self.refusal["details"]))
            #expect(timedOut.refusal["code"]?.stringValue == "owner.unreachable")
        }
    }

    @Test func aKeychainCallThatAnswersGivesItsAnswer() async throws {
        let answer = try await BoundedKeychain.run(service: Self.service, account: "install-key-answers") { Int32(7) }
        #expect(answer == 7)
    }

    #if (DEBUG || CMUX_BLOCKING_CHECKS) && canImport(Darwin) // the meter is compiled only with the detector
    /// RFD 0226 slice 3: the Keychain gate is the first `blocking` op. Awaited from the main actor, none of it (the
    /// request's JSON, the hand-off to Rust, the thread Rust starts) runs on the main thread: the meter
    /// (``blockingBridgeCall(_:_:)``) records any call of it there, whatever its time. Prints the main-thread time
    /// per call, the PR's before and after number.
    @MainActor @Test func theKeychainGateNeverRunsOnTheMainThread() async throws {
        let blocking = BlockingViolationTable(startsDrain: false)
        let calls = 200
        let started = ContinuousClock.now
        try await BlockingViolationTable.$scoped.withValue(blocking) {
            for index in 0..<calls {
                let answer = try await BoundedKeychain.run(service: Self.service, account: "install-key-main-\(index % 4)") { Int32(index) }
                #expect(answer == Int32(index))
            }
        }
        let wall = ContinuousClock.now - started
        let onMain = BlockingDetector(table: blocking).bridgeCalls.first { $0.op == "keychain.bounded" }
        let mainCalls = onMain?.slowCalls ?? 0, mainNanos = onMain?.totalNanos ?? 0
        print("rfd0226-slice3 keychain.bounded from the main actor: \(calls) calls, \(mainCalls) on the main thread, "
            + "main-thread time total \(mainNanos) ns, per call \(mainNanos / UInt64(calls)) ns, "
            + "max \(onMain?.maxNanos ?? 0) ns; wall \(wall)")
        #expect(mainCalls == 0, "the Keychain gate ran on the main thread \(mainCalls) times, \(mainNanos) ns")
    }
    #endif

    /// The relay sends the refusal as is, not "the cmux API did not answer".
    @Test func theRelaySendsTheKeychainRefusalAsIs() async throws {
        let refusal = Self.refusal
        let relay = CloudCredentialRelay(
            post: { _, _, _ in (200, Data("{}".utf8)) },
            token: { throw KeychainTimedOut(refusal: refusal) },
            invalidate: {},
            session: { CloudCredentialRelay.Session(signedIn: true, team: nil) },
            allowedOps: { ["cloud.machine.list"] })
        let call = AppsProviderCall(requestID: 1, app: CloudCredentialRelay.app, origin: "script", op: CloudCredentialRelay.relayOp,
                                    params: .object(["op": .string("cloud.machine.list"), "params": .object([:])]))
        let answer = await relay.answer(call)
        #expect(answer.ok == false)
        #expect(answer.body == Self.refusal)
    }

    /// The card's text names the item, from the app server's answer (the relay's details) or the local error.
    @Test func theCardNamesTheKeychainItem() {
        let named = "\"\(Self.service)\" (account \(Self.account)) within 10 s"
        let fromServer = CloudAppOpFailure(code: "cmux.cloud.upstream_error", message: "x", details: Self.refusal["details"])
        #expect(CloudStrings.errorText(fromServer).contains(named))
        #expect(CloudStrings.errorText(KeychainTimedOut(refusal: Self.refusal)).contains(named))
        #expect(!CloudStrings.errorText(CloudAppOpFailure(code: "cmux.cloud.upstream_error", message: "x")).contains("Keychain"))
    }
}
