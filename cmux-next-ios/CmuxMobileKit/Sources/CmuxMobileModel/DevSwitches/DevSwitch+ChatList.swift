import Foundation

extension DevSwitch {
    /// The agent chat transcript's list core: `steady` puts a row in only once its exact height is
    /// known and takes a page of older rows in one step; `classic` estimates and resizes.
    public static let chatList = DevSwitch("chat.list", title: "Chat List", default: "steady", [
        "steady": "Steady (exact heights first)", "steady-trust": "Steady, no first-show check", "classic": "Classic",
    ])
}
