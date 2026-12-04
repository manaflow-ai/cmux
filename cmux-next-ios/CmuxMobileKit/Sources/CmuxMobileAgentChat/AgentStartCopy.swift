import Foundation

/// The words of a chat the phone starts itself (an agent tab no one sent a message in yet):
/// its working row while it starts, the folder-trust ask, and why a message came back.
public enum AgentStartCopy {
    /// "Starting Claude…": the first message's working row while the Mac starts the agent.
    public static func starting(_ agent: String) -> String {
        String(localized: "mobile.agentChat.start.starting \(agent)", bundle: .module)
    }

    /// "Waiting for MacBook Pro…": the Mac is offline; the messages wait and go when it is back.
    public static func waiting(_ mac: String) -> String {
        String(localized: "mobile.agentChat.start.waiting \(mac)", bundle: .module)
    }

    /// "Trust app?": the ask's title, as the Mac's pane asks before an agent first runs in a folder.
    public static func trustTitle(_ folder: String) -> String {
        String(localized: "mobile.agentChat.start.trustTitle \(folder)", bundle: .module)
    }

    /// Why the ask comes, under its title.
    public static func trustBody(_ mac: String) -> String {
        String(localized: "mobile.agentChat.start.trustBody \(mac)", bundle: .module)
    }

    public static var trust: String { String(localized: "mobile.agentChat.start.trust", bundle: .module) }
    public static var dontTrust: String { String(localized: "mobile.agentChat.start.dontTrust", bundle: .module) }

    /// A message that came back because the person chose Don't Trust.
    public static func notTrusted(_ folder: String) -> String {
        String(localized: "mobile.agentChat.start.notTrusted \(folder)", bundle: .module)
    }

    /// The Mac's own question before a chat starts in the home folder itself.
    public static var homeTitle: String { String(localized: "mobile.agentChat.start.homeTitle", bundle: .module) }
    public static var homeBody: String { String(localized: "mobile.agentChat.start.homeBody", bundle: .module) }
    public static var useHome: String { String(localized: "mobile.agentChat.start.useHome", bundle: .module) }
    public static var dontStart: String { String(localized: "mobile.agentChat.start.dontStart", bundle: .module) }
    /// A message that came back because the person chose not to start in the home folder.
    public static var homeDeclined: String { String(localized: "mobile.agentChat.start.homeDeclined", bundle: .module) }

    /// A folder above the home folder (`/`, `/Users`): the Mac never starts a chat there.
    public static func aboveHome(_ folder: String) -> String {
        String(localized: "mobile.agentChat.start.aboveHome \(folder)", bundle: .module)
    }

    /// An older Mac starts a tab's chat only from its own first message.
    public static func notStarted(agent: String, mac: String) -> String {
        String(localized: "mobile.agentChat.start.notStarted \(agent) \(mac)", bundle: .module)
    }

    /// The Mac refused or failed the start: its reason.
    public static func failed(_ reason: String) -> String {
        String(localized: "mobile.agentChat.start.failed \(reason)", bundle: .module)
    }

    /// The Mac stayed offline too long: the messages come back to the composer.
    public static func offline(_ mac: String) -> String {
        String(localized: "mobile.agentChat.start.offline \(mac)", bundle: .module)
    }

    /// Stop before the chat started: the messages come back.
    public static var stopped: String { String(localized: "mobile.agentChat.start.stopped", bundle: .module) }

    /// Anything but a message while the chat starts.
    public static func busy(_ agent: String) -> String {
        String(localized: "mobile.agentChat.start.busy \(agent)", bundle: .module)
    }
}
