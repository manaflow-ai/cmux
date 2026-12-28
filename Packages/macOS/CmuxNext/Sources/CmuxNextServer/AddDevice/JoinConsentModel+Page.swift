public import Foundation; public import CmuxNextSettings
public import CmuxNextCloud
public import CmuxNextPages
import os
import CmuxNextCompat

extension JoinConsentModel {
    /// The Labs switch (`labs.machineJoin`): the screen and control consents, and Mac Screen's gate.
    public var enabled: Bool { services.enabled() }

    /// Whether this Mac has `surface`'s switch and sheet. The person's other Macs ask to open here with that Labs
    /// switch on or off (acpmux asks either way), so theirs always is.
    func offers(_ surface: JoinConsentSurface) -> Bool { surface == .signedInMachines || enabled }

    /// The switches show: this Mac holds a join credential that is not revoked.
    public var shown: Bool { status?.credentialPresent == true && status?.revoked != true }

    /// Share This Mac's join default (Z4): whether the last join read is to `auth`'s person's own account.
    public func ownsJoin(_ auth: CloudAuth?) -> Bool { shareJoin?.isOwn(signedIn: auth) ?? false }

    /// ``ownsJoin(_:)`` after reading the join again (``readJoinForShare()``).
    public func readOwnJoin(_ auth: CloudAuth?) async -> Bool { await readJoinForShare()?.isOwn(signedIn: auth) ?? false }

    /// The Labs switch turned on or off: what was read before no longer counts, then it reads.
    public func featureChanged() async {
        featureSwitched()
        await refresh()
    }

    /// The sheet's Settings…: Settings > Devices opens at the switch the sheet asks about, so the person
    /// finds where it lives. It answers nothing: the sheet stays up, nothing is written, and any press
    /// (a click, a key, Accessibility) may open it, since only the person's own click on Allow or on the
    /// switch there grants.
    public func showSettings() {
        guard let surface = ask?.surface else { return }
        openSettings(surface)
    }

    /// SECURITY: the Settings page turns a switch on only from the person's own click or key in that page,
    /// spent once, and only one the HID system made (`backs`): a posted click (the cmux-cua helper's, or a
    /// remote driver's) never grants more. Off needs none, since it narrows. A refusal is logged with its
    /// reason and answers "Only a click by the person at this Mac can allow this."
    public static func requirePersonGesture(_ context: PageCallContext, page: String, backs: (@MainActor (TimeInterval) -> Bool)?,
                                            claim: @MainActor (TimeInterval) -> Bool) throws {
        let refuse = { (why: String) -> PageError in
            logger.error("join consent: the Settings page's on refused: \(why, privacy: .public)")
            return PageError(code: PageNativeOp.userOnlyCode, message: JoinConsentStrings.personOnly)
        }
        guard context.page == page else { throw refuse("asked from another page (\(context.page))") }
        guard context.userGesture, let event = context.gestureEvent else { throw refuse("no click or key of the person's came with it") }
        guard backs?(event) == true else { throw refuse("the click is not the HID system's own input (posted by a process or a remote driver)") }
        guard claim(event) else { throw refuse("that click already turned a switch on") }
    }

    /// Settings > Devices' join block (`devices_join` in the host lists); nil while it does not show.
    public func pageData() -> Data? {
        guard shown, let status else { return nil }
        let team = status.teamName ?? status.teamId ?? ""
        let name = status.name ?? status.machineId ?? ""
        // This Mac and each other one by the end of its id, as the machine picker names them on the other Macs.
        let machines = services.machines()
        let own = status.ownMachineID.map { " · " + JoinedMachine.idEnd($0, among: JoinedMachine.liveIDs(machines)) } ?? ""
        let macs = machines.filter { $0.opensAsMac && $0.id != status.ownMachineID }.map {
            JoinConsentPage.Mac(id: $0.id, name: $0.shownName, detail: $0.which(among: machines, here: status.machineIdsHere))
        }
        // Read but not the person's: the switches show what acpmux holds, and none can change, off included
        // (acpmux takes a revoke only from the person too), so no Turn All Off either.
        var proven = true
        if case .notProven? = unread { proven = false }
        let known = consentSupported == true && consent != nil && proven
        let why = consentSupported == false ? JoinConsentUnread.unsupported : unread ?? .readFailed(nil)
        let page = JoinConsentPage(
            title: JoinConsentStrings.section, joined: JoinConsentStrings.joined(team: team, name: name) + own, help: enabled ? JoinConsentStrings.help : "",
            error: lastError ?? (consentSupported == false || consent == nil || !proven ? why.pageText(macScreen: enabled) : nil),
            busy: writing,
            known: known,
            revokeAll: known || !proven ? nil : JoinConsentStrings.revokeAll,
            switches: JoinConsentSurface.allCases.filter(offers).map {
                JoinConsentPage.Switch(surface: $0.rawValue, title: JoinConsentStrings.title($0), help: JoinConsentStrings.switchHelp($0),
                                       keywords: JoinConsentStrings.searchWords($0), on: consent?.allows($0) == true)
            },
            macsTitle: JoinConsentStrings.title(.signedInMachines), macs: macs)
        return try? JSONCoders.encodeSnakeCase(page)
    }
}

/// The JSON shape of ``JoinConsentModel/pageData()``.
private nonisolated struct JoinConsentPage: Encodable {
    struct Switch: Encodable {
        var surface, title, help: String
        /// What Settings search also finds the switch by, beside its title and help: the page's language
        /// and English.
        var keywords: [String]
        var on: Bool
    }

    /// Another of the person's joined Macs.
    struct Mac: Encodable {
        var id, name, detail: String
    }

    var title, joined, help: String
    var error: String?
    /// A write is in flight: the page disables the switches.
    var busy: Bool
    /// acpmux's record is known (read, or a write's answer): without it the page disables the switches,
    /// which would otherwise show an off nobody confirmed.
    var known: Bool
    /// While the record is unknown, the label of the action that turns both off (off always works); nil
    /// while it is known.
    var revokeAll: String?
    var switches: [Switch]
    var macsTitle: String
    var macs: [Mac]
}
