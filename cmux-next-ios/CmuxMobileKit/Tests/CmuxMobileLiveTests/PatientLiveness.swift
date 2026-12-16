import Foundation
import CmuxMobileTransport
@testable import CmuxMobileLive

/// The session every kit test makes unless it tests the liveness check itself.
///
/// The liveness check (``DaemonTerminalSession/armLiveness()``) judges the attach channel by
/// time: a `send` unanswered for 2 s, or 3 s with no frame, gets a `ping`, and a ping unanswered
/// for 2 s closes the channel and reattaches. The kit runs every suite at once, and a starved
/// test process can go seconds without running the fake daemon's reply, so a test that was not
/// about liveness saw its channel closed mid-test and then waited for a write that never came
/// (ios-fast hung `manyUnansweredSendsStillGoOut` on cmux#64037, six suites stalled together at
/// 437b9b63). Here the waits are an hour, past every test's bound, so only a test that asks for
/// liveness gets it: `TerminalSelfRecoveryTests` and the liveness tests of
/// `DaemonTerminalReattachKeepsGridTests` make theirs with the product's waits on a ``LinkTestClock``
/// they move by hand (``SessionClockDriver``). `tests/test_kit_sessions_patient_liveness.py` fails a
/// test file that makes a session any other way.
///
/// The hold on keys typed before the attach (``DaemonTerminalSession/inputHoldLimit``, 10 s) is
/// the same kind of wait: it was measured on the wall clock, so a starved kit run whose attach
/// took longer than 10 s dropped the typed keys and the test waited for them until its watchdog
/// (`TerminalAttachPlaceTests` "timed out waiting for the keys typed before the attach"). Here the
/// hold's clock stands still; a test about the hold sets ``DaemonTerminalSession/now`` itself.
///
/// Added in #71657; #73277 put the kit back to 2026-11-22 and took this file with it while the
/// guard stayed, so every kit session went back to the product's waits on the wall clock (T38).
extension DaemonTerminalSession {
    static let patientLiveness: Duration = .seconds(3600)
    /// The time the typed-key hold reads in a patient session: it never moves.
    static let patientHoldClock: TimeInterval = 1000

    static func patient(
        surface: Int,
        terminalID: String? = nil,
        tabResourceID: String? = nil,
        programName: String = "zsh",
        clientInfo: [String: String] = [:],
        clock: any Clock<Duration> = ContinuousClock(),
        open: @escaping @Sendable () async throws -> DaemonClient,
        openInput: (@Sendable () async throws -> DaemonClient)? = nil,
        fromKept: Bool = false,
        generation: String? = nil
    ) -> DaemonTerminalSession {
        let session = DaemonTerminalSession(
            surface: surface, terminalID: terminalID, tabResourceID: tabResourceID, programName: programName,
            clientInfo: clientInfo, clock: clock, open: open, openInput: openInput, fromKept: fromKept,
            generation: generation)
        session.livenessSendWait = patientLiveness
        session.livenessQuietWait = patientLiveness
        session.livenessPingTimeout = patientLiveness
        session.now = { patientHoldClock }
        return session
    }
}
