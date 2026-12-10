import Foundation

/// The words of a chat the phone starts itself (an agent tab no one sent a message in yet):
/// its working row while it starts, the home-folder question, and why a message came back.
public enum AgentStartCopy {
    /// "Starting Claude…": the first message's working row while the Mac starts the agent.
    public static func starting(_ agent: String) -> String {
        String(localized: "mobile.agentChat.start.starting \(agent)", bundle: .module)
    }

    /// "Waiting for MacBook Pro…": the Mac is offline; the messages wait and go when it is back.
    public static func waiting(_ mac: String) -> String {
        String(localized: "mobile.agentChat.start.waiting \(mac)", bundle: .module)
    }

    /// A message that came back because its folder isn't trusted for agents (the person chose
    /// Not Now, or the Mac refused the trust answer).
    public static func notTrusted(_ folder: String) -> String {
        String(localized: "mobile.agentChat.start.notTrusted \(folder)", bundle: .module)
    }

    /// ``notTrusted(_:)`` for the workspace's own agent-home folder, which the Mac makes for a
    /// workspace with no folder and names by an id nobody reads: say whose folder it is instead.
    public static var notTrustedWorkspaceFolder: String {
        String(localized: "mobile.agentChat.start.notTrustedWorkspaceFolder", bundle: .module)
    }

    /// A message that came back because the person marked its folder Don't Trust: the phone asks
    /// no trust question over that answer; it changes on the Mac.
    public static func markedUntrusted(_ folder: String) -> String {
        String(localized: "mobile.agentChat.start.markedUntrusted \(folder)", bundle: .module)
    }

    /// ``markedUntrusted(_:)`` for the workspace's own agent-home folder (see
    /// ``notTrustedWorkspaceFolder``): never the id.
    public static var markedUntrustedWorkspaceFolder: String {
        String(localized: "mobile.agentChat.start.markedUntrustedWorkspaceFolder", bundle: .module)
    }

    /// The Mac's own question before a chat starts in the home folder itself.
    public static var homeTitle: String { String(localized: "mobile.agentChat.start.homeTitle", bundle: .module) }
    public static var homeBody: String { String(localized: "mobile.agentChat.start.homeBody", bundle: .module) }
    public static var useHome: String { String(localized: "mobile.agentChat.start.useHome", bundle: .module) }
    public static var dontStart: String { String(localized: "mobile.agentChat.start.dontStart", bundle: .module) }
    /// The Mac's own folder trust question before an agent starts in a folder nobody trusted yet,
    /// answered here as on the Mac (T45: the phone answers it itself, no trip to the Mac).
    public static var trustTitle: String { String(localized: "mobile.agentChat.start.trustTitle", bundle: .module) }
    public static var trustBody: String { String(localized: "mobile.agentChat.start.trustBody", bundle: .module) }
    public static var trustFolder: String { String(localized: "mobile.agentChat.start.trustFolder", bundle: .module) }
    public static var notNow: String { String(localized: "mobile.agentChat.start.notNow", bundle: .module) }
    /// A message that came back because the person chose not to start in the home folder.
    public static var homeDeclined: String { String(localized: "mobile.agentChat.start.homeDeclined", bundle: .module) }

    /// A folder above the home folder (`/`, `/Users`): the Mac never starts a chat there.
    public static func aboveHome(_ folder: String) -> String {
        String(localized: "mobile.agentChat.start.aboveHome \(folder)", bundle: .module)
    }

    /// A Mac too old to start a tab's chat from the phone: the one line after Send, the
    /// message back in the composer. Never shown before a Send (I51).
    public static func update(_ mac: String) -> String {
        String(localized: "mobile.agentChat.start.update \(mac)", bundle: .module)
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
