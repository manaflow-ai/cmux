import Foundation

/// What the person set that hostd hears on its stdin: iPhones browsing this Mac's folders (hostd's `folders`
/// link service) and whether the person is at this Mac (hostd's `presence`, CMUX-2252). The app only carries
/// them; which folders a phone may list and open, and how an ask's push reads, stay in hostd.
struct MobileHostSwitches {
    /// `mobile.phoneFolderAccess` (on by default).
    var phoneFolderAccess = true
    /// The last `presence` line; none until the app knows (hostd then rings every ask, as before).
    var presenceLine: Data?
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

    /// Whether the person is at this Mac and whether their `mobile.phoneAlerts` is `always`: kept for each new hostd
    /// and sent to the running one when it changes. Away, or always, an agent's ask rings the phone; at the Mac it
    /// goes quiet.
    public func setPresence(away: Bool, ringsAlways: Bool) {
        let line = MobileHostLaunch.presenceLine(away: away, ringsAlways: ringsAlways)
        guard line != switches.presenceLine else { return }
        switches.presenceLine = line
        process?.send(line)
    }

    /// The switches for a new hostd, sent right after the site-data switch, before its token.
    func sendSwitches(to child: MobileHostProcess) {
        if let line = switches.presenceLine { child.send(line) }
        child.send(MobileHostLaunch.phoneFolderAccessLine(enabled: switches.phoneFolderAccess))
    }
}
