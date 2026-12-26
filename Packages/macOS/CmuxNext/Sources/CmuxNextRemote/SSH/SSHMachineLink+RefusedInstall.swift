extension SSHMachineLink {
    /// Shows why no install may run on a machine that cannot connect, until the person's Reconnect or
    /// the redialing link connects. False, and nothing changes, in the cases of ``startInstallToConnect()``.
    public func refuseInstallToConnect(_ reason: String) -> Bool {
        guard startInstallToConnect() else { return false }
        handle(.installFinished(.failure(reason)))
        return true
    }
}
