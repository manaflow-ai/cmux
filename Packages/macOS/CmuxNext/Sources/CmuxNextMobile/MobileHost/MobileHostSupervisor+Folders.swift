import Foundation

/// iPhones browsing this Mac's folders (hostd's `folders` link service). The app only carries the
/// person's switch; which folders a phone may list and open, and each phone's own allow, stay in hostd.
extension MobileHostSupervisor {
    /// The person's `mobile.phoneFolderAccess` switch (on by default): kept for each new hostd and
    /// sent to the running one now. Off, hostd stops every phone's folder access at once and clears
    /// its list of allowed phones. Unlike the site-data switch every build sends it: the folders are
    /// hostd's own to serve, so no app-side exporter decides whether hostd hears it.
    public func setPhoneFolderAccess(enabled: Bool) {
        phoneFolderAccess = enabled
        process?.send(MobileHostLaunch.phoneFolderAccessLine(enabled: enabled))
    }

    /// The switch for a new hostd, sent right after the site-data switch, before its token.
    func sendPhoneFolderAccess(to child: MobileHostProcess) {
        child.send(MobileHostLaunch.phoneFolderAccessLine(enabled: phoneFolderAccess))
    }
}
