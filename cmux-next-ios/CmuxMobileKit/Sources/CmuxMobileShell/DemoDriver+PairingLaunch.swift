#if os(iOS) && DEBUG
import CmuxMobileLive
import Foundation

/// `-cmux-mobile-demo pairing-*`: the Chief tab while the phone's own pairing code
/// (``LinkPairing/finish(_:macID:onWaiting:)``) answers a Mac's `auth` frames as hostd sends them
/// (``LinkPairingRehearsal``). Aziz, 2026-12-09: "When i first launch the app i sometimes get this
/// loading state saying i still need approval (it disappears after a few secs)."
/// - `pairing-reconnect`: a paired phone reconnects while its Mac's app decides by itself (its list
///   still loading after a relaunch, or the tagged dev build letting its own phone in): held for
///   4 s, then in. Before the fix the phone said "Approve this iPhone" for those 4 s.
/// - `pairing-asked`: a new phone: held for 1 s, then the Mac asks its person, and nobody has
///   answered yet. "Approve this iPhone on Mac Studio" stays.
/// - `pairing-revoked`: a phone that was paired, removed on the Mac, asks again: paired, then a new
///   link held for 1 s, then the Mac asks. The banner comes back.
/// - `pairing-older-mac`: a Mac from before `asked` sends only `pending`: asked, as before.
extension DemoDriver {
    nonisolated static let pairingLaunchNames: Set<String> = ["pairing-reconnect", "pairing-asked", "pairing-revoked", "pairing-older-mac"]

    func pairingLaunch(_ name: String) async {
        shell.tab = .chief
        let mac = "Mac Studio"
        let held = LinkPairingRehearsal.Step(after: .milliseconds(200), #"{"pending":true,"asked":false}"#)
        let asked = LinkPairingRehearsal.Step(after: .seconds(1), #"{"pending":true,"asked":true}"#)
        let steps: [LinkPairingRehearsal.Step]
        switch name {
        case "pairing-reconnect": steps = [held, .init(after: .seconds(4), #"{"ok":true}"#)]
        case "pairing-older-mac": steps = [.init(after: .milliseconds(200), #"{"pending":true}"#)]
        case "pairing-revoked":
            shell.demoPairing = .paired
            try? await Task.sleep(for: .seconds(1.5))
            steps = [held, asked]
        default: steps = [held, asked]
        }
        shell.demoPairing = .idle
        let outcome = await LinkPairingRehearsal.play(steps, macID: "mac-studio") { [shell] in
            shell.demoPairing = .waiting(mac: mac)
        }
        if case .paired = outcome { shell.demoPairing = .paired }
    }
}
#endif
