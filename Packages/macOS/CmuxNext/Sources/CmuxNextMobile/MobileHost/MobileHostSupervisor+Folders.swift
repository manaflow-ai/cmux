import Foundation

/// What the person set that hostd hears on its stdin: iPhones browsing this Mac's folders (hostd's `folders`
/// link service) and when an agent's ask rings the phone (hostd's `presence`, CMUX-2252). The app only carries
/// them; which folders a phone may list and open, and how an ask's push reads, stay in hostd.
struct MobileHostSwitches {
    /// `mobile.phoneFolderAccess` (on by default).
    var phoneFolderAccess = true
    /// `mobile.phoneAlerts` is `always` (off by default: the phone rings only while the person is away).
    var ringsAlways = false
}

extension MobileHostSupervisor {
    /// The person's `mobile.phoneFolderAccess` switch (on by default): kept for each new hostd and
    /// sent to the running one now. Off, hostd stops every phone's folder access at once and clears
    /// its list of allowed phones. Unlike the site-data switch every build sends it: the folders are
    /// hostd's own to serve, so no app-side exporter decides whether hostd hears it.
    public func setPhoneFolderAccess(enabled: Bool) {
        switches.phoneFolderAccess = enabled
        process?.send(MobileHostLaunch.phoneFolderAccessLine(enabled: enabled))
    }

    /// Whether the person's `mobile.phoneAlerts` is `always`: kept for each new hostd and sent to the running one
    /// when it changes. Always, every agent's ask rings the phone; else it goes quiet while the person is at the Mac.
    public func setPhoneAlerts(ringsAlways: Bool) {
        guard ringsAlways != switches.ringsAlways else { return }
        switches.ringsAlways = ringsAlways
        process?.send(MobileHostLaunch.phoneAlertsLine(ringsAlways: ringsAlways))
    }

    /// The switches for a new hostd, sent right after the site-data switch, before its token.
    func sendSwitches(to child: MobileHostProcess) {
        child.send(MobileHostLaunch.phoneAlertsLine(ringsAlways: switches.ringsAlways))
        child.send(MobileHostLaunch.phoneFolderAccessLine(enabled: switches.phoneFolderAccess))
    }
}
