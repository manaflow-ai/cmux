import CmuxMobileTransport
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

    /// A message that came back because the person marked its folder Don't Trust: the phone asks
    /// no trust question over that answer; it changes on the Mac.
    public static func markedUntrusted(_ folder: String) -> String {
        String(localized: "mobile.agentChat.start.markedUntrusted \(folder)", bundle: .module)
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

    // MARK: The Mac refuses this iPhone's agent chats

    /// The Mac's reason (`data.reason`) when the person removed this iPhone from it (Settings >
    /// Devices on the Mac): acpmux and the daemon refuse its agent chats until it is paired again.
    public static let removedReason = "device.revoked"
    /// The Mac's reason when its daemon is from a cmux older than this iPhone's lane to its agents
    /// (`daemon.outdated`, from an older Mac's mobile host): it passes once the Mac updates.
    public static let outdatedReasons: Set<String> = ["daemon.outdated"]
    /// The Mac's reason when this iPhone's channel presented a credential the Mac app has since
    /// replaced with a newer one, as it does at each of its launches and reconnects: not a
    /// removal. The channel comes back on the new credential (`AcpmuxHub.isChannelFailure`), and
    /// what failed meanwhile says the link's "Reconnecting to <Mac>…".
    public static let replacedReason = "device.replaced"
    /// The Mac's reason when the person changed this iPhone's Full access since its channel
    /// connected: not a removal either. The next channel is served by the setting it has now
    /// (`AcpmuxHub.isChannelFailure`).
    public static let accessChangedReason = "device.full_access_changed"
    /// The Mac's reason when it has not issued this iPhone its pairing record yet (the seconds
    /// after pairing): the start is asked again, quietly
    /// (`LiveWorkspaceCreationBackend.askedWhilePending`).
    public static let pendingReason = "device.pending"
    /// The Mac's reasons when its cmux is finishing an update: its daemon restarting on the new
    /// version (`daemon.updating`, from hostd), or its agent service still the one from before the
    /// update, which the Mac app replaces at its launch (`acpmux.outdated`, from the daemon). They
    /// pass in a moment, so the start is asked again quietly
    /// (`LiveWorkspaceCreationBackend.askedWhilePending`), and only a start still refused past the
    /// last pause says so. Nothing for the person to update (not ``outdatedReasons``).
    public static let updatingReasons: Set<String> = ["daemon.updating", "acpmux.outdated"]
    /// The Mac's reason when Chief there runs on an agent service of its own, apart from the one
    /// the phone's lane reaches, which takes this iPhone's chats only while its Full access is on
    /// (hostd, Chief's lane). Nothing passes by itself: never asked again.
    public static let chiefSeparateReason = "chief.separate_agent_service"
    /// The Mac's reason when an older cmux runs Chief there, which takes this iPhone's chats only
    /// while its Full access is on (hostd, Chief's lane). Never asked again either.
    public static let chiefOwnerOutdatedReason = "chief.owner_outdated"
    /// The Mac's reason when cmux there could not confirm this iPhone's access for Chief's lane
    /// (its app's agent service silent or absent, or a record without the setting): opening cmux on
    /// the Mac lets it confirm. Never asked again either.
    public static let chiefUnconfirmedReason = "chief.access_unconfirmed"

    /// This iPhone was removed from the Mac: `mac` is its name, nil when the phone knows none.
    public static func removed(_ mac: String?) -> String {
        guard let mac, !mac.isEmpty else { return String(localized: "mobile.agentChat.refused.removed", bundle: .module) }
        return String(localized: "mobile.agentChat.refused.removedFrom \(mac)", bundle: .module)
    }

    /// The Mac's cmux is older than this iPhone's lane to its agents: `mac` is its name, nil when
    /// the phone knows none.
    public static func outdated(_ mac: String?) -> String {
        guard let mac, !mac.isEmpty else { return String(localized: "mobile.agentChat.refused.outdated", bundle: .module) }
        return String(localized: "mobile.agentChat.refused.outdatedOn \(mac)", bundle: .module)
    }

    /// The Mac's cmux is finishing an update: `mac` is its name, nil when the phone knows none.
    public static func updating(_ mac: String?) -> String {
        guard let mac, !mac.isEmpty else { return String(localized: "mobile.agentChat.refused.updating", bundle: .module) }
        return String(localized: "mobile.agentChat.refused.updatingOn \(mac)", bundle: .module)
    }

    /// The Mac is still setting up this iPhone's access (``pendingReason``) after the start's quiet
    /// tries: `mac` is its name, nil when the phone knows none.
    public static func pending(_ mac: String?) -> String {
        guard let mac, !mac.isEmpty else { return String(localized: "mobile.agentChat.refused.pending", bundle: .module) }
        return String(localized: "mobile.agentChat.refused.pendingOn \(mac)", bundle: .module)
    }

    /// Chief on the Mac runs on an agent service of its own (``chiefSeparateReason``): `mac` is its
    /// name, nil when the phone knows none.
    public static func chiefSeparate(_ mac: String?) -> String {
        guard let mac, !mac.isEmpty else { return String(localized: "mobile.agentChat.refused.chiefSeparate", bundle: .module) }
        return String(localized: "mobile.agentChat.refused.chiefSeparateOn \(mac)", bundle: .module)
    }

    /// An older cmux runs Chief on the Mac (``chiefOwnerOutdatedReason``): `mac` is its name, nil
    /// when the phone knows none.
    public static func chiefOwnerOutdated(_ mac: String?) -> String {
        guard let mac, !mac.isEmpty else { return String(localized: "mobile.agentChat.refused.chiefOwnerOutdated", bundle: .module) }
        return String(localized: "mobile.agentChat.refused.chiefOwnerOutdatedOn \(mac)", bundle: .module)
    }

    /// cmux on the Mac could not confirm this iPhone's access for Chief's lane
    /// (``chiefUnconfirmedReason``): `mac` is its name, nil when the phone knows none.
    public static func chiefUnconfirmed(_ mac: String?) -> String {
        guard let mac, !mac.isEmpty else { return String(localized: "mobile.agentChat.refused.chiefUnconfirmed", bundle: .module) }
        return String(localized: "mobile.agentChat.refused.chiefUnconfirmedOn \(mac)", bundle: .module)
    }

    /// The phone's own sentence for a Mac's refusal of this iPhone's agent chats, read from the
    /// reply's reason whatever its code says, never the Mac's English; nil for any other reason,
    /// which the caller says as before. A refusal of the channel, not of this iPhone (a replaced
    /// credential, a changed Full access), says the link's "Reconnecting to <Mac>…". Chief's lane
    /// says why Chief there takes this iPhone's chats only with Full access on
    /// (``chiefSeparateReason``, ``chiefOwnerOutdatedReason``), or that cmux there could not confirm
    /// this iPhone's access (``chiefUnconfirmedReason``).
    public static func refusal(_ reason: String?, mac: String? = nil) -> String? {
        guard let reason else { return nil }
        if reason == removedReason { return removed(mac) }
        if outdatedReasons.contains(reason) { return outdated(mac) }
        if updatingReasons.contains(reason) { return updating(mac) }
        if reason == chiefSeparateReason { return chiefSeparate(mac) }
        if reason == chiefOwnerOutdatedReason { return chiefOwnerOutdated(mac) }
        if reason == chiefUnconfirmedReason { return chiefUnconfirmed(mac) }
        if reason == replacedReason || reason == accessChangedReason { return LinkError.reconnectingLine(macName: mac) }
        return nil
    }
}
