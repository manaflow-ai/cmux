public import CmuxNextDaemon

extension GoneMachineSessions {
    /// The home daemon's records (`list-personal`) and its `forget-session` with force. Built here, in a function
    /// body, because a closure over main-actor state in a stored property's lazy initializer does not compile.
    public convenience init(home: DaemonService) {
        self.init(
            records: { [weak home] in home?.store.personal.sessions ?? [] },
            forget: { [weak home] session in
                guard let connection = home?.connection else { throw CancellationError() }
                _ = try await connection.forgetSession(session, force: true)
            }
        )
    }
}
