public import CmuxNextCompat

@MainActor
extension DaemonHealthTarget {
    public var isDaemonConnected: Bool {
        if case .connected = store.connectionState { return true }
        return false
    }

    public var daemonIdentityPID: Int32? { store.identity?.pid }

    public var daemonConnectCount: Int { store.connects }

    public func bindHealthSignals(_ receiver: @escaping @Sendable (AppHealthDaemonSignal) -> Void) {
        health.bind { signal in receiver(AppHealthDaemonSignal(signal)) }
    }

    public func hasRecentDaemonAnswer() -> Bool {
        health.answered()
    }

    public func dropDaemonTransport() async -> Bool {
        guard let connection else { return false }
        await connection.dropTransport()
        return true
    }

    public func daemonSocketPath() async -> String? {
        (try? await endpoint())?.socketPath
    }
}

private extension AppHealthDaemonSignal {
    init(_ signal: DaemonHealthSink.Signal) {
        switch signal {
        case .started: self = .started
        case .ready(let pid): self = .ready(pid: pid)
        case .exited: self = .exited
        case .restoring: self = .restoring
        case .requestTimedOut: self = .requestTimedOut
        case .requestAnswered: self = .requestAnswered
        case .pageListenerMissing: self = .pageListenerMissing
        case .pageListenerReady: self = .pageListenerReady
        }
    }
}
