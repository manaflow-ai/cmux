public import Foundation; public import CmuxNextSettings
public import CmuxNextCloud
public import CmuxNextPages
import os
import CmuxNextCompat

extension JoinConsentModel {
    /// The Labs switch (`labs.machineJoin`).
    public var enabled: Bool { services.enabled() }

    /// The switches show: the Labs switch is on and this Mac holds a join credential that is not revoked.
    public var shown: Bool { services.enabled() && status?.credentialPresent == true && status?.revoked != true }

    /// Share This Mac's join default (Z4): whether the last join read is to `auth`'s person's own account.
    public func ownsJoin(_ auth: CloudAuth?) -> Bool { shareJoin?.isOwn(signedIn: auth) ?? false }

    /// ``ownsJoin(_:)`` after reading the join again (``readJoinForShare()``).
    public func readOwnJoin(_ auth: CloudAuth?) async -> Bool { await readJoinForShare()?.isOwn(signedIn: auth) ?? false }

    /// The Labs switch turned on or off: what was read before no longer counts, then it reads.
    public func featureChanged() async {
        featureSwitched()
        await refresh()
    }

    /// Mac Screen's gate: a fresh read, then what it allows.
    public func macScreenGate(control: Bool, requester: String) async -> Bool {
        guard enabled else { return true }
        // SECURITY: a capture fixture (debug.join_consent) never authorizes a live session.
        // Checked again after the read: a fixture set while it ran never authorizes either.
        if fixtureActive() { return false }
        let allowed = await allowsMacScreen(control: control, requester: requester)
        return allowed && !fixtureActive()
    }

    /// What the last read allows a running Mac Screen session.
    public func macScreenPermits(control: Bool) -> Bool {
        guard enabled else { return true }
        return !fixtureActive() && permitsMacScreen(control: control)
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
        // Read but not the person's: the switches show what acpmux holds, and none can change, off included
        // (acpmux takes a revoke only from the person too), so no Turn All Off either.
        var proven = true
        if case .notProven? = unread { proven = false }
        let known = consentSupported == true && consent != nil && proven
        let why = consentSupported == false ? JoinConsentUnread.unsupported : unread ?? .readFailed(nil)
        let page = JoinConsentPage(
            title: JoinConsentStrings.section, joined: JoinConsentStrings.joined(team: team, name: name), help: JoinConsentStrings.help,
            error: lastError ?? (consentSupported == false || consent == nil || !proven ? why.pageText : nil),
            busy: writing,
            known: known,
            revokeAll: known || !proven ? nil : JoinConsentStrings.revokeAll,
            switches: surfaces.map { JoinConsentPage.Switch($0, on: consent?.allows($0) == true) })
        return try? JSONCoders.encodeSnakeCase(page)
    }
}

/// The JSON shape of ``JoinConsentModel/pageData()`` and ``JoinConsentModel/browsersPageData()``.
nonisolated struct JoinConsentPage: Encodable {
    struct Switch: Encodable {
        var surface, title, help: String
        /// What Settings search also finds the switch by, beside its title and help: the page's language
        /// and English.
        var keywords: [String]
        var on: Bool

        init(_ surface: JoinConsentSurface, on: Bool) {
            self.surface = surface.rawValue
            title = JoinConsentStrings.title(surface)
            help = JoinConsentStrings.switchHelp(surface)
            keywords = JoinConsentStrings.searchWords(surface)
            self.on = on
        }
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
}
