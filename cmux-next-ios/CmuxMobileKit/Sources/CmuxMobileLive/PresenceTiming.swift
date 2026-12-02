/// The presence socket's timing, apart from the socket: ``PresenceListener`` waits on it, and
/// the Linux test build, which has no socket, can read it.
enum PresenceTiming {
    /// Poll interval while the socket is down.
    static let pollInterval: Duration = .seconds(20)
    static let helloTimeout: Duration = .seconds(10)

    /// The socket's retry after `failures` failures in a row: 2 s, 4 s, 8 s, then the poll interval.
    static func retryDelay(afterFailures failures: Int) -> Duration {
        failures < 4 ? .seconds(1 << max(failures, 0)) : pollInterval
    }
}
