import StackAuth

/// Logs the Stack SDK's refresh-token rejections, the one session clear the
/// SDK makes on its own (on a 400/401 from the token endpoint, during any
/// background token read). Without it that clear leaves no persisted trace.
struct StackRefreshRejectionLog: StackAuthRefreshRejectionObserver {
    let log: AuthDebugLog

    /// Routes the SDK's rejections to the unified log. Idempotent.
    static func install() { _ = installed }

    private static let installed: Void = {
        StackAuthRefreshRejectionReporting.setObserver(StackRefreshRejectionLog(log: AuthDebugLog()))
    }()

    func stackAuthRefreshTokenRejected(_ rejection: StackAuthRefreshRejection) {
        log.notice(Self.rejectedLine(rejection))
    }

    func stackAuthRefreshNotFromTokenServer(statusCode: Int) {
        log.notice(Self.keptLine(statusCode: statusCode))
    }

    static func rejectedLine(_ rejection: StackAuthRefreshRejection) -> String {
        "auth.session.clear cause=refresh_rejected status=\(rejection.statusCode) reason=\(rejection.reason)"
    }

    static func keptLine(statusCode: Int) -> String {
        "auth.session.kept cause=refresh_non_json_rejection status=\(statusCode)"
    }
}
