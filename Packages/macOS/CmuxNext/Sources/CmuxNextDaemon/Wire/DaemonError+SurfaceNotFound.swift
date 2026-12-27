public import CmuxNextCompat
extension DaemonError {
    /// The daemon has neither a runtime nor a tab for the surface a command named (`surface.not_found`):
    /// the terminal was closed. Asking again gets the same answer, so callers stop instead of retrying.
    /// A surface whose tab is still placed (its shell can start again) is refused without this code.
    public static let surfaceNotFoundCode = "surface.not_found"

    /// Whether the daemon refused this request because its surface no longer exists (``surfaceNotFoundCode``).
    public var isSurfaceNotFound: Bool {
        if case .command(_, _, let code, _, _) = self { return code == Self.surfaceNotFoundCode }
        return false
    }

    /// Whether `error` is the daemon's refusal of a surface that no longer exists (``isSurfaceNotFound``).
    public static func surfaceNotFound(_ error: any Error) -> Bool { (error as? DaemonError)?.isSurfaceNotFound == true }
}
