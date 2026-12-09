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

    /// The trust question for a folder the person marked Don't Trust, as the Mac's receipt says it
    /// ("You marked app Don't Trust"), with Trust Folder and Not Now under it.
    public static func markedTitle(_ folder: String) -> String {
        String(localized: "mobile.agentChat.start.markedTitle \(folder)", bundle: .module)
    }
    public static var markedBody: String { String(localized: "mobile.agentChat.start.markedBody", bundle: .module) }

    /// The Mac's own question before a chat starts in the home folder itself.
    public static var homeTitle: String { String(localized: "mobile.agentChat.start.homeTitle", bundle: .module) }
    public static var homeBody: String { String(localized: "mobile.agentChat.start.homeBody", bundle: .module) }
    /// The iPhone's own question before a chat starts in a user's home folder (New Task, New Agent
    /// Chat With…), its path under it: "this home folder", since the phone can't tell whose it is.
    public static var homeFolderTitle: String { String(localized: "mobile.agentChat.start.homeFolderTitle", bundle: .module) }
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

    /// RED (t45-75803-red-6): the old refusals.
    public static func homeNotTrusted(_ agent: String) -> String {
        "\(agent) isn't trusted in your home folder, so it didn't start. Choose another folder, or trust your home folder on the Mac."
    }
    public static func notTrustedOnMac(_ agent: String, folder: String) -> String {
        "\(agent) isn't trusted in \(folder) yet, so it didn't start. Choose another folder, or trust the folder on the Mac."
    }

    /// The Mac didn't record the person's Trust Folder (`mac`: its name).
    public static func trustNotRecorded(_ mac: String) -> String {
        String(localized: "mobile.agentChat.start.trustNotRecorded \(mac)", bundle: .module)
    }

    /// The Mac didn't record Trust Folder because this iPhone's Full access is off there.
    public static func trustNotRecordedFullAccess(_ mac: String) -> String {
        String(localized: "mobile.agentChat.start.trustNotRecordedFullAccess \(mac)", bundle: .module)
    }

    /// Trust Folder for the home folder itself, which the phone doesn't record without the person's
    /// own "Start in your home folder?" there (and the Mac's own home rule refuses): the person
    /// tapped Trust Folder, so never "the chat didn't start in your home folder".
    public static var homeTrustNotRecorded: String {
        String(localized: "mobile.agentChat.start.homeTrustNotRecorded", bundle: .module)
    }

    /// A start refused for a folder nobody answered the trust question for, after Not Now (or
    /// nothing could ask): the start asks it again on the next try.
    public static func notTrustedYet(_ agent: String, folder: String) -> String {
        String(localized: "mobile.agentChat.start.notTrustedYet \(agent) \(folder)", bundle: .module)
    }

    /// A start refused for a folder the person marked Don't Trust, after Not Now.
    public static func markedUntrusted(_ folder: String) -> String {
        String(localized: "mobile.agentChat.start.markedUntrusted \(folder)", bundle: .module)
    }

    /// A new chat's pick, named as the person saw it ("effort High", "mode Plan", "Fast mode On"),
    /// in a note that it couldn't be applied.
    public static func effortPick(_ name: String) -> String {
        String(localized: "mobile.agentChat.pick.effort \(name)", bundle: .module)
    }
    public static func modePick(_ name: String) -> String {
        String(localized: "mobile.agentChat.pick.mode \(name)", bundle: .module)
    }
    public static func optionPick(_ option: String, value: String) -> String {
        String(localized: "mobile.agentChat.pick.option \(option) \(value)", bundle: .module)
    }

    /// A pick the Mac's agent (`agent`) no longer offers: the chat starts on the agent's own value.
    public static func pickNotOffered(_ pick: String, agent: String) -> String {
        String(localized: "mobile.agentChat.pick.notOffered \(pick) \(agent)", bundle: .module)
    }

    /// Picks the phone couldn't check: the Mac didn't list the agent's options.
    public static func picksNotRead(_ picks: [String]) -> String {
        let list = picks.formatted(.list(type: .and, width: .narrow))
        return String(localized: "mobile.agentChat.pick.notRead \(list)", bundle: .module)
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
