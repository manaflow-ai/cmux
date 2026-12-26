import Foundation

/// Text of the join consent (Resources/AddDevice.xcstrings).
public nonisolated struct JoinConsentStrings {
    public nonisolated init() {}
    private static func s(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "AddDevice", bundle: .localizedModule)
    }

    static var section: String { s("devices.join.section", "This Mac on Your Team") }
    static func joined(team: String, name: String) -> String {
        String(format: s("devices.join.joined", "Joined to %1$@ as %2$@"), team, name)
    }
    static var help: String {
        s("devices.join.help", "Your team's machines reach this Mac through the mesh. They cannot see or control it until you allow it here.")
    }
    static func title(_ surface: JoinConsentSurface) -> String {
        switch surface {
        case .screen: s("devices.join.screen", "Screen sharing")
        case .control: s("devices.join.control", "Control")
        case .signedInMachines: s("devices.join.signedInMachines", "Your other Macs")
        case .signedInBrowsers: s("devices.join.signedInBrowsers", "Allow my signed-in browsers")
        }
    }
    static func switchHelp(_ surface: JoinConsentSurface) -> String {
        switch surface {
        case .screen: s("devices.join.screenHelp", "Your team's machines can see this screen")
        case .control: s("devices.join.controlHelp", "Your team's machines can move the pointer and type here")
        case .signedInMachines: s("devices.join.signedInMachinesHelp", "Your other Macs signed in to this account can open workspaces and terminals here")
        case .signedInBrowsers:
            s("devices.join.signedInBrowsersHelp",
              "A browser signed in to your account can type in terminals here. It can do everything you can do on this Mac: read and delete your files, run programs and use your keys.")
        }
    }
    /// Settings search's words for a switch, beside its title and help: the localized ones, then the English
    /// ones (a search finds a setting in English in every language, as the schema rows' search does).
    static func searchWords(_ surface: JoinConsentSurface) -> [String] {
        let localized: String, english: String
        switch surface {
        case .screen:
            localized = s("devices.join.screenSearch", "screen sharing, share screen, see my screen, let my team see")
            english = "screen sharing, share screen, see my screen, let my team see"
        case .control:
            localized = s("devices.join.controlSearch", "remote control, let my team control, take control, mouse and keyboard")
            english = "remote control, let my team control, take control, mouse and keyboard"
        case .signedInMachines:
            localized = s("devices.join.signedInMachinesSearch", "other macs, open workspaces, remote workspaces, same account")
            english = "other macs, open workspaces, remote workspaces, same account"
        case .signedInBrowsers:
            localized = s("devices.join.signedInBrowsersSearch", "browser access, web access, open this mac in a browser, remote terminal, signed-in browsers")
            english = "browser access, web access, open this mac in a browser, remote terminal, signed-in browsers"
        }
        var words: [String] = []
        for word in (localized + "," + english).split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces).lowercased() })
        where !word.isEmpty && !words.contains(word) {
            words.append(word)
        }
        return words
    }
    static var onFailed: String { s("devices.join.onFailed", "Still off: this Mac could not confirm it was you") }
    static var confirmUnavailable: String {
        s("devices.join.confirmUnavailable", "Still off: this Mac can't ask for Touch ID or your login password, so it can't confirm it's you.")
    }
    /// The confirm's reason (LocalAuthentication shows it after the app's name).
    public static func confirmReason(_ surface: JoinConsentSurface) -> String {
        switch surface {
        case .screen: s("devices.join.confirm.screen", "allow your team's machines to see this Mac's screen")
        case .control: s("devices.join.confirm.control", "allow your team's machines to control this Mac")
        case .signedInMachines: s("devices.join.confirm.signedInMachines", "allow your other Macs signed in to this account to open workspaces on this Mac")
        case .signedInBrowsers:
            s("devices.join.confirm.signedInBrowsers", "allow browsers signed in to your cmux account to type in terminals on this Mac")
        }
    }
    static var offFailed: String { s("devices.join.offFailed", "It could not be turned off. Try again.") }
    static var unread: String {
        s("devices.join.unread", "This Mac could not read what it allows, so Mac Screen is refused until it can. The switches come back when it reads again.")
    }
    static var notRunning: String {
        s("devices.join.notRunning", "cmux's background service isn't running, so Mac Screen is refused.")
    }
    static var refusedDaemon: String {
        s("devices.join.refusedDaemon", "cmux doesn't trust the program answering for its background service, so Mac Screen is refused.")
    }
    static var noAnswer: String {
        s("devices.join.noAnswer", "cmux's background service did not answer, so cmux can't read what this Mac allows. Mac Screen is refused until it can.")
    }
    static var olderDaemon: String {
        s("devices.join.olderDaemon", "An older copy of cmux's background service is running, so cmux can't read what this Mac allows. Quit it so cmux runs its own.")
    }
    /// Another install's acpmux (`path`) answers on cmux's socket: it shows what it holds, and cmux can't prove it's you there.
    static func otherDaemon(_ path: String) -> String {
        String(format: s("devices.join.otherDaemon", "Another copy of cmux's background service is running (%@), so these can't change. Quit it so cmux runs its own."), path)
    }
    static var notProven: String {
        s("devices.join.notProven", "cmux could not prove it's you to its background service, so these can't change. Quit and reopen cmux to try again.")
    }
    /// The Settings switch's or the sheet's Allow refused an input that is not the person's own click.
    public static var personOnly: String { s("devices.join.personOnly", "Only a click by the person at this Mac can allow this.") }
    static var notJoined: String { s("devices.join.notJoined", "Still off: this Mac is not joined to a team, or its join was revoked.") }
    static var changedMeanwhile: String {
        s("devices.join.changedMeanwhile", "Still off: the Labs switch or the settings changed while it was being turned on. Try again.")
    }
    static var confirmCancelled: String {
        s("devices.join.confirmCancelled", "Still off: Touch ID or your login password was cancelled, so this Mac could not confirm it was you.")
    }
    static func acpmuxRefused(_ said: String) -> String {
        String(format: s("devices.join.acpmuxRefused", "cmux's background service did not take it: %@"), said)
    }
    static var busy: String { s("devices.join.busy", "Still saving the last change. Try again in a moment.") }
    static var revokeAll: String { s("devices.join.revokeAllSurfaces", "Turn All Off") }
    static var unsupported: String { s("devices.join.unsupported", "Still off: this Mac's cmux needs an update before you can allow this") }
    /// Who asked, when acpmux recorded only the refusal.
    static var teamMachine: String { s("devices.join.ask.teamMachine", "A machine on your team") }
    /// Who asked for a workspace, when acpmux did not record which Mac.
    static var otherMac: String { s("devices.join.ask.otherMac", "One of your other Macs") }

    // The browsers' group.
    static var browsersSection: String { s("devices.browsers.section", "Your Browsers") }
    static var browsersHelp: String {
        s("devices.browsers.help", "Off until you turn it on. Turning it off disconnects those browsers in about a second. Programs they already started keep running.")
    }
    static func browsersAccount(_ email: String) -> String {
        String(format: s("devices.browsers.account", "For browsers signed in as %@"), email)
    }
    /// `account` is the platform id of the account this Mac is joined with.
    static func browsersOtherAccount(_ account: String) -> String {
        String(format: s("devices.browsers.otherAccount", "This Mac is joined with a different cmux account (%@) than the one signed in here, so this can't be turned on."), account)
    }
    static var browsersUnknownAccount: String {
        s("devices.browsers.unknownAccount", "cmux can't tell which account this Mac is joined with, so this can't be turned on.")
    }
    static var browsersSignedOut: String { s("devices.browsers.signedOut", "Sign in to cmux on this Mac to turn this on.") }
    static var browsersNotJoined: String {
        s("devices.browsers.notJoined", "This Mac is not joined to your cmux account, so browsers can't reach it. Signing in to cmux on this Mac joins it.")
    }
    static var browsersUnread: String {
        s("devices.browsers.unread", "cmux could not read this setting from its background service, so it can't change here. Quit and reopen cmux to try again.")
    }
    static var browsersTurnOff: String { s("devices.browsers.turnOff", "Turn Off") }

    // The one-time sheet.
    static func askTitle(_ refusal: JoinConsentRefusal) -> String {
        switch refusal.surface {
        case .screen: String(format: s("devices.join.ask.screen", "%@ asked to see this screen."), refusal.requester)
        case .control: String(format: s("devices.join.ask.control", "%@ asked to control this Mac."), refusal.requester)
        case .signedInMachines:
            String(format: s("devices.join.ask.signedInMachines", "%@ asked to open a workspace on this Mac."), refusal.requester)
        // Never asked (``JoinConsentModel/refused(_:)``).
        case .signedInBrowsers: title(refusal.surface)
        }
    }
    static func askQuestion(_ surface: JoinConsentSurface) -> String {
        switch surface {
        case .screen: s("devices.join.ask.screenQuestion", "Allow screen sharing from your team's machines?")
        case .control: s("devices.join.ask.controlQuestion", "Allow control from your team's machines?")
        case .signedInMachines: s("devices.join.ask.signedInMachinesQuestion", "Allow your other Macs signed in to this account to open workspaces here?")
        case .signedInBrowsers: switchHelp(surface)
        }
    }
    static var askNote: String { s("devices.join.ask.note", "You can change this later in Settings > Devices.") }
    static var deny: String { s("devices.join.ask.deny", "Deny") }
    /// The sheet's decline: Not now for a workspace ask (it is answered once), Deny otherwise.
    static func decline(_ surface: JoinConsentSurface) -> String {
        surface == .signedInMachines ? s("devices.join.ask.notNow", "Not now") : deny
    }
    static var allow: String { s("devices.join.ask.allow", "Allow") }
    /// The sheet's way to Settings > Devices, at the switch it asks about; it never answers the ask.
    static var settings: String { s("devices.join.ask.settings", "Settings…") }
}

#if DEBUG
/// `debug.join_consent`'s line (the app's DebugJoinConsent): one acpmux proved as the person, over a fixture record.
@MainActor
public final class JoinConsentFixtureLine: JoinConsentLine {
    public var record = JoinConsentRecord(signedInBrowsers: false)
    public var isPerson: Bool { true }
    public var supportsConsent: Bool { true }
    public init() {}
    public func read() async -> JoinConsentRecord? { record }
    public func set(_ surface: JoinConsentSurface, granted: Bool, ticket: JoinConsentGrantTicket?) async -> JoinConsentRecord? {
        guard ticket?.write({}) ?? true else { return nil }
        record.set(surface, granted)
        return record
    }
    public func close() {}
}
#endif
