public import Foundation

// Where the app's Chief owner listens, as hostd hears it after it started.
//
// hostd is launched with the owner's session and, when the app is already connected to the owner, its socket
// (`CMUX_MOBILE_CHIEF_SOCKET`). Launched before that, it works the socket out from the folder of the app's own
// daemon socket. A cmux-tui session picks its own socket folder, so the two can differ (a long `$TMPDIR` sends
// the app daemon to `/tmp` and leaves the shorter Chief session where it was): hostd then refused every phone's
// Chief channel until it was restarted. The `chief` control line tells the running hostd (`chief_place.rs`).

extension MobileHostLaunch {
    /// The `chief` control line: the owner's socket, or `null` while the app is not connected to it.
    public static func chiefLine(socket: String?) -> Data {
        anyLine(["type": "chief", "socket": socket.map { $0 as Any } ?? NSNull()])
    }
}

extension MobileHostSupervisor {
    /// The Chief owner's socket as the app knows it now: kept for each new hostd and sent to the running one
    /// when it changed. `serial` orders the reads, as ``setDaemonReadiness(_:serial:)`` does: an older read
    /// never replaces a newer one.
    public func setChiefSocket(_ socket: String?, serial: UInt64) {
        guard serial > chiefSerial else { return }
        chiefSerial = serial
        let line = MobileHostLaunch.chiefLine(socket: socket)
        guard chiefLine != line else { return }
        chiefLine = line
        process?.send(line)
    }
}
