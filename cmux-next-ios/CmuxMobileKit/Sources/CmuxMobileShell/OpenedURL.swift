import CmuxMobileLive
import CmuxMobileModel
import Foundation

/// What a URL the system hands the app opens (`onOpenURL`, a universal link): a Mac's invite for a
/// new machine (the Pair Another Machine sheet, its code filled in) or a cmux link. Nothing else is
/// opened. A phone pairs with a Mac of its own account by itself (the Mac allows it), so there is
/// no Mac pairing code to open. DEBUG and Demo builds also take `cmux-dev://switch?…`, which sets a
/// developer switch (``DevSwitchCommand``) and leaves the person's navigation as it is.
enum OpenedURL: Equatable {
    /// `https://cmux.com/pair?i=…`: the Pair Another Machine sheet with the code.
    case machineInvite(MachineInvite)
    case link(CmuxLink)
    /// `cmux-dev://switch?…` (DEBUG and Demo builds only; other builds never make this case).
    case devSwitch(DevSwitchCommand)

    /// What `url` opens; nil when the app opens nothing for it.
    init?(url: URL) {
        #if DEBUG
        if let command = DevSwitchCommand(url: url) {
            self = .devSwitch(command)
            return
        }
        #endif
        if let invite = MachineInvite(url: url) {
            self = .machineInvite(invite)
        } else if let link = CmuxLink(url: url) {
            self = .link(link)
        } else {
            return nil
        }
    }
}
