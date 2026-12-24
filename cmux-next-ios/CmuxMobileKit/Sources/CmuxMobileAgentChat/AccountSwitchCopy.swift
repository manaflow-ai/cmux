import Foundation

public enum AccountSwitchCopy {
    /// The chat went on in a fork this screen does not open itself.
    public static var continued: String {
        String(localized: "mobile.agentChat.accountSwitch.continued",
               defaultValue: "This chat continues in a copy on the new account. Open it from Chats.", bundle: .module)
    }
}
