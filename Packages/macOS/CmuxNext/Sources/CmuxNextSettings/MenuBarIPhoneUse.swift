/// A phone an agent drives now (iPhone Use), for the Computer Use menu bar item's list.
public struct MenuBarIPhoneUse: Hashable, Sendable {
    /// The phone id (`sim:<udid>`, `dev:<udid>`), the Stop row's `device`.
    public var phoneID: String
    public var phoneName: String
    /// The agent's name; nil: "An agent".
    public var agent: String?

    public init(phoneID: String, phoneName: String, agent: String?) {
        self.phoneID = phoneID
        self.phoneName = phoneName
        self.agent = agent
    }
}
