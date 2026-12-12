import Foundation

extension DevSwitch {
    /// How rows that a tapped disclosure puts into the chat's list, or takes out of it, arrive: the
    /// steps under a "Worked for" line. `cut`: in one frame, and the rows under them move the same
    /// frame. `spring`: on the disclosure's spring, as the rows of a finished turn fold. Read at each tap.
    public static let chatDiscloseRows = DevSwitch("chat.discloseRows", title: "Chat Rows a Disclosure Shows", default: "cut", [
        "cut": "In one frame", "spring": "On the disclosure's spring",
    ])
}
