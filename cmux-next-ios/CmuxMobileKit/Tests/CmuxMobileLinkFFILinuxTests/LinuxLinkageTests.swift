// RFD 0051 route 2: Swift calling the Rust FFI through the checked-in uniffi binding on Linux.
// These tests link libcmux_mobile_link_ffi.a and cross the boundary for real: strings, records,
// enums, integers and optionals, errors lifted from Rust, a Swift observer Rust calls, and an
// async call. Run with rust/scripts/build-linux-ffi.sh (the manifest only defines this target
// under its env).
import Foundation
import Testing
import CmuxMobileLinkFFI

/// Records the link events Rust sends to a Swift observer, on whichever library thread sends them.
private final class RecordingObserver: LinkObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var received: [LinkEvent] = []
    var events: [LinkEvent] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func onEvent(event: LinkEvent) {
        lock.lock()
        received.append(event)
        lock.unlock()
    }
}

private enum ConnectOutcome: Equatable, Sendable {
    case connected
    case threw(CmuxMobileError)
    case threwOther(String)
    case timedOut
}

/// Hands the first outcome to the waiting test and drops the rest. The test waits on this, not on the
/// FFI task, so a foreign future that never completes (and ignores cancellation) cannot hold it.
private final class FirstOutcome: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ConnectOutcome, Never>?

    init(_ continuation: CheckedContinuation<ConnectOutcome, Never>) {
        self.continuation = continuation
    }

    func resume(_ outcome: ConnectOutcome) {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: outcome)
    }
}

@Suite struct LinuxLinkageTests {
    @Test func aStringComesBackFromRust() {
        // The checksum check in the binding's init already ran: a mismatched library fails here.
        #expect(cmuxMobileVersion() == "0.1.0")
    }

    @Test func anEnumComesBackFromRust() {
        #expect(linkOpenSide(url: "https://github.com/login") == .phone)
        #expect(linkOpenSide(url: "http://localhost:3000/") == .mac)
        #expect(linkOpenSide(url: "javascript:alert(1)") == .notWeb)
    }

    @Test func aRecordOfSequencesAndOptionalsComesBack() {
        // A sequence of records with optional fields in; a record of sequences, a u32 and a bool out.
        let plan = classicCleanupPlan(
            bundleId: "com.cmux.app",
            keychain: [
                KeychainLeftover(service: nil, account: "stack-auth-access-linkage"),
                KeychainLeftover(service: "com.cmux.app.auth", account: "kept"),
            ],
            defaultsKeys: ["has_tokens", "cmuxMobile.kept"])
        #expect(plan == ClassicCleanupPlan(
            keychainDeletes: [KeychainDelete(service: "", account: "stack-auth-access-linkage")],
            defaultsDeletes: ["has_tokens"], kept: 2, markDone: true))
        // An absent optional sequence: nothing is planned, and the next launch tries again.
        #expect(classicCleanupPlan(bundleId: "com.cmux.app", keychain: nil, defaultsKeys: ["has_tokens"])
            == ClassicCleanupPlan(keychainDeletes: [], defaultsDeletes: [], kept: 0, markDone: false))
    }

    @Test func integersAndOptionalsCrossWhole() {
        // A u64 above 32 bits comes back whole: the next beat of a 2^40 ms grid is nearly a period away.
        // The first call fixes the grid's anchor (a whole minute of the wall clock, taken after the call's
        // own instant): measured on that call, a minute's first millisecond would put the beat at zero.
        _ = keepaliveBeatDelayMs(periodMs: 1)
        let period: UInt64 = 1 << 40
        let wait = keepaliveBeatDelayMs(periodMs: period)
        #expect(wait <= period)
        #expect(wait > period - 3_600_000)
        // An optional i64 in, a bool out.
        #expect(classicCleanupDue(marker: nil))
        #expect(!classicCleanupDue(marker: classicCleanupVersion()))
    }

    @Test func aRustErrorLiftsToASwiftError() throws {
        #expect(try vncJson(operation: "vnc_keysym", request: #"{"hidUsage":4}"#) == #"{"keysym":97}"#)
        #expect(throws: VncJsonError.UnknownOperation(operation: "vnc_nope")) {
            try vncJson(operation: "vnc_nope", request: "{}")
        }
        #expect(throws: VncJsonError.self) {
            try vncJson(operation: "vnc_keysym", request: "{")
        }
    }

    @Test func anAsyncCallCallsASwiftObserverAndLiftsItsError() async {
        // An empty backend address is refused before any socket opens. On the way Rust calls the Swift
        // observer (connecting, then disconnected), and the refusal must come back through the
        // foreign-future poll and the error lift instead of hanging. A hang ends the test as timedOut
        // after 60 s; the stuck call is left behind rather than awaited.
        let observer = RecordingObserver()
        var timer: Task<Void, Never>?
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<ConnectOutcome, Never>) in
            let first = FirstOutcome(continuation)
            Task {
                do {
                    _ = try await connect(
                        baseUrl: "", token: "", teamId: "linkage",
                        deviceId: "a2b4c6d8-1e3f-4a5b-8c7d-9e0f1a2b3c4d",
                        macDeviceId: "6f1c2a7e-0b1d-4c55-9a43-2d8e5b7f3c10",
                        transport: .webRtc, observer: observer)
                    first.resume(.connected)
                } catch let error as CmuxMobileError {
                    first.resume(.threw(error))
                } catch {
                    first.resume(.threwOther(String(describing: error)))
                }
            }
            timer = Task {
                guard (try? await Task.sleep(nanoseconds: 60_000_000_000)) != nil else { return }
                first.resume(.timedOut)
            }
        }
        timer?.cancel()
        #expect(outcome == .threw(.InvalidArgument(message: "base_url is empty")))
        #expect(observer.events == [
            .connecting(transport: .webRtc),
            .disconnected(reason: "invalid argument: base_url is empty"),
        ])
        await resetWarmState()
    }
}
