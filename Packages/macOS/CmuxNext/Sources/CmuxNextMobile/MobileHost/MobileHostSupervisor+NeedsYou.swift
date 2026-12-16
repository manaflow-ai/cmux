public import Foundation

/// The app Feed's open requests as hostd serves them to phones (`needs_you.rs`).
extension MobileHostSupervisor {
    /// The app Feed's open requests (#33818) of `user`'s feed: kept for each new hostd of that
    /// account and sent to the running one now when it serves that account. hostd serves them to
    /// phones and pushes each one once. Another account's set replaces the kept one outright.
    public func setNeedsYou(_ requests: [MobileHostNeedsYouRequest], user: String) {
        let line = MobileHostLaunch.needsYouLine(requests)
        guard needsYou?.user != user || needsYou?.line != line else { return }
        needsYou = (user, line)
        if processUser == user { process?.send(line) }
    }

    /// Forgets the kept set (the feed's account changed or signed out): no hostd started from now
    /// gets it. Nothing goes to the running hostd: an empty set would close each request on that
    /// account's phones, while the account change itself ends that hostd.
    public func clearNeedsYou() {
        needsYou = nil
    }

    /// The `needs_you` line a hostd started now for `user` gets: only that account's own.
    func needsYouForHostd(user: String) -> Data? {
        guard let needsYou, needsYou.user == user else { return nil }
        return needsYou.line
    }
}
