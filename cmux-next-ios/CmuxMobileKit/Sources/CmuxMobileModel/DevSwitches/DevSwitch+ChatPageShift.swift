import Foundation

extension DevSwitch {
    /// How the agent chat's transcript keeps a reader's row in place inside the list update that puts
    /// rows in above them (an older page). `twice`: as before, the rows' height is added to the offset
    /// at each of the two times UIKit asks for it in one update. `once`: it is added once, and the
    /// chat takes up no following from the offsets written inside that update. `chat.landing` at
    /// `whole` implies `once`.
    public static let chatPageShift = DevSwitch("chat.pageShift", title: "Chat Page Shift", default: "twice", [
        "twice": "Twice in an update (as before)", "once": "Once in an update",
    ])
}
