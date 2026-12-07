public import Foundation

extension MobileHostSupervisor {
    /// Starting cmux from a phone (`mobile.startFromPhone`, with iPhone connections on and an account
    /// signed in). Replayed to each hostd launch; hostd makes or deletes the standby key and
    /// `standby.json` (and the service's copy of the key) and answers `standby_state`. Turned off while no
    /// hostd runs, the files at `directory` go here, so the helper holds no socket.
    public func setStandby(enabled: Bool, directory: URL?) {
        guard standbyEnabled != enabled else { return }
        standbyEnabled = enabled
        let delivered = process?.send(MobileHostLaunch.standbyLine(enabled: enabled)) ?? false
        if !enabled, !delivered, let directory { MobileHostStandby.clear(directory: directory) }
    }
}
