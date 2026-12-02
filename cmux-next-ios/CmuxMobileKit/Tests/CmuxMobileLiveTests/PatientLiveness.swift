import CmuxMobileTransport
@testable import CmuxMobileLive

/// The session every kit test makes unless it tests the liveness check itself.
///
/// The liveness check (``DaemonTerminalSession/armLiveness()``) judges the attach channel by
/// wall-clock time: a `send` unanswered for 2 s, or 3 s with no frame, gets a `ping`, and a
/// ping unanswered for 2 s closes the channel and reattaches. The kit runs every suite at
/// once, and a starved simulator can go seconds without running the fake daemon's reply, so
/// a test that was not about liveness saw its channel closed mid-test and then waited for a
/// write that never came (ios-fast hung `manyUnansweredSendsStillGoOut` on cmux#64037, six
/// suites stalled together at 437b9b63). Here the waits are an hour, past every test's
/// bound, so only a test that asks for liveness gets it: `TerminalSelfRecoveryTests` makes
/// its sessions with the product's waits. `tests/test_kit_sessions_patient_liveness.py`
/// fails a test file that makes a session any other way.
extension DaemonTerminalSession {
    static let patientLiveness: Duration = .seconds(3600)

    static func patient(
        surface: Int,
        terminalID: String? = nil,
        programName: String = "zsh",
        clientInfo: [String: String] = [:],
        open: @escaping @Sendable () async throws -> DaemonClient,
        openInput: (@Sendable () async throws -> DaemonClient)? = nil,
        openBackground: (@Sendable () async throws -> DaemonClient)? = nil
    ) -> DaemonTerminalSession {
        let session = DaemonTerminalSession(
            surface: surface, terminalID: terminalID, programName: programName,
            clientInfo: clientInfo, open: open, openInput: openInput, openBackground: openBackground)
        session.livenessSendWait = patientLiveness
        session.livenessQuietWait = patientLiveness
        session.livenessPingTimeout = patientLiveness
        return session
    }
}
