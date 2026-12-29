import AppKit
import CmuxNextCompat
import CmuxNextMobile

/// What the iPhone host's hostd says as it goes (cmux-next-ios/PROTOCOL.md "Why a Mac is offline"), decided from
/// the running key ``IPhoneHostService`` keeps (`<user> NUL <team>`), and the Mac's sleep and wake it says it on.
@MainActor enum IPhoneHostOffline {
    /// The account (Stack user id) of a running key.
    static func owner(of key: String) -> String? {
        var copy = key
        return copy.withUTF8 { buf in
            let n = buf.count
            guard n > 0 else { return nil }
            var i = 0
            while i < n && buf[i] != 0 { i += 1 }
            if i == 0 { return nil }
            if i == n { return key }
            return String(decoding: buf[0..<i], as: UTF8.self)
        }
    }

    /// Why the hostd of `running` stops when the host wants `account` with connections `allowed`: connections
    /// off, or the account it served left this Mac (a sign-out, another account signed in). Nil when nothing ran,
    /// or the same account only switched team (its next hostd is this Mac again at once).
    static func farewell(running: String?, allowed: Bool, account: IPhoneHostService.Account?) -> MobileHostOfflineReason? {
        guard let owner = running.flatMap(owner(of:)) else { return nil }
        if !allowed { return .connectionsOff }
        return account?.userID == owner ? nil : .signedOut
    }

    /// The Mac's sleep and wake, posted on `workspace` (NSWorkspace's center): `power(true)` as it goes to sleep
    /// (hostd says so while its socket stays half open), `power(false)` after the wake (hostd registers again).
    static func observePower(_ workspace: NotificationCenter, _ power: @escaping @MainActor (_ asleep: Bool) -> Void) -> [MainActorObservation] {
        [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)].map { name, asleep in
            MainActorObservation(name, center: workspace) { power(asleep) }
        }
    }
}
