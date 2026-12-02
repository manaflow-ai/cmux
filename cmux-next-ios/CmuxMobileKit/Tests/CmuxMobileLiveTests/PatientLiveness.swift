import CmuxMobileTransport
@testable import CmuxMobileLive

/// The session every kit test makes.
///
/// It added hour-long waits to the attach channel's liveness check, which closed a channel after
/// a few wall-clock seconds without an answer and so cut tests short on a starved simulator
/// (ios-fast hung `manyUnansweredSendsStillGoOut` on cmux#64037). That check is gone (undone
/// with cmux#49296), so the session is the product's own; the one way to make it stays, and
/// `tests/test_kit_sessions_patient_liveness.py` still fails a test file that makes a session
/// any other way, so a check like it can come back in one place.
extension DaemonTerminalSession {
    static func patient(
        surface: Int,
        terminalID: String? = nil,
        programName: String = "zsh",
        clientInfo: [String: String] = [:],
        open: @escaping @Sendable () async throws -> DaemonClient,
        openInput: (@Sendable () async throws -> DaemonClient)? = nil
    ) -> DaemonTerminalSession {
        DaemonTerminalSession(
            surface: surface, terminalID: terminalID, programName: programName,
            clientInfo: clientInfo, open: open, openInput: openInput)
    }
}
