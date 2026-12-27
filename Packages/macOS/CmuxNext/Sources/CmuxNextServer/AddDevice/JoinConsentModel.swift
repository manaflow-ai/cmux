import Foundation
public import Observation
import os

/// This Mac's join consent: the switches of Settings > Devices, the one-time sheet on the first
/// refused request, and Mac Screen's gate. Turning a switch on needs a line acpmux proved as the person
/// (``JoinConsentLine/isPerson``). It reads only when asked (Settings opening, the app coming forward,
/// a write, a Mac Screen ticket).
///
/// One serial owner: the model is the only holder of consent state, and every read, write, ticket and
/// press runs through it on the main actor. Each one takes the next generation when it starts; a result
/// is applied only while its generation is still the newest, and an older one is dropped.
/// SECURITY: fail closed. Mac Screen serves only on an explicit `granted` from the read of the current
/// generation, and as "not joined" only on acpmux's explicit `consentRequired: false`. An error, a
/// missing capability, a dropped read or a write in flight never allows.
@MainActor @Observable
public final class JoinConsentModel {
    public private(set) var status: JoinStatus?
    /// The join status Share This Mac's join default reads (Z4), whatever the Labs switch: the last
    /// ``readJoinForShare()`` or the page's last read. Nil under a capture fixture.
    public private(set) var shareJoin: JoinStatus?
    /// acpmux's record, as the switches show it; nil before the first read, when the read failed, or when
    /// acpmux has no record. After a write whose own read failed, the record acpmux answered the write with.
    public private(set) var consent: JoinConsentRecord?
    /// SECURITY: the record of the last applied read that got through, narrowed by a revoke the moment it
    /// starts. Only this gates Mac Screen; the record a write answered with never does.
    @ObservationIgnored private var verified: JoinConsentRecord?
    /// This Mac's acpmux has `machine-consent-v1` (without it nothing is granted); nil when none answered.
    public private(set) var consentSupported: Bool?
    /// Why the last applied read left the page without a record it may change; nil when it has one.
    public private(set) var unread: JoinConsentUnread?
    /// Why the last write failed; nil after a success.
    public private(set) var lastError: String?
    /// The refused request the one-time sheet shows; nil while it is hidden.
    public private(set) var ask: JoinConsentRefusal?
    /// Why the sheet's Allow did not take; the sheet stays up showing it.
    public private(set) var askError: String?
    /// A write is in flight: the switches and the sheet's buttons are disabled, another write or press
    /// does nothing, and no Mac Screen ticket is allowed until it ends.
    public private(set) var writing = false
    /// Shows and hides the sheet; the app sets the panel, tests record it.
    @ObservationIgnored public var present: @MainActor (Bool) -> Void = { _ in }
    /// Opens Settings > Devices at the switch of a surface (the sheet's Settings…); the app sets it to its
    /// Settings window. It only shows the page: it answers nothing and grants nothing.
    @ObservationIgnored public var openSettings: @MainActor (JoinConsentSurface) -> Void = { _ in }
    /// Redraws a showing sheet (its buttons follow ``writing``).
    @ObservationIgnored public var redraw: @MainActor () -> Void = {}
    /// After each change applied: the app stops a Mac Screen session the consent no longer allows.
    @ObservationIgnored public var changed: @MainActor () -> Void = {}
    /// SECURITY: a capture fixture stands in for this Mac's join (the app's DEBUG `debug.join_consent`), so the
    /// app's Mac Screen gate never authorizes a live session. Always false in a Release build.
    @ObservationIgnored public var fixtureActive: @MainActor () -> Bool = { false }
    @ObservationIgnored let services: JoinConsentServices
    /// Invalidated by ``featureSwitched()`` and, in the app, by every settings load as it happens.
    public nonisolated let grantGate = JoinConsentGrantGate()
    /// The newest request's generation; only its result is applied.
    @ObservationIgnored var generation = 0
    /// A read was asked for while a write was in flight (and dropped): the write reads again before it
    /// ends, so a change acpmux made meanwhile is never lost behind the write's own read.
    @ObservationIgnored private var askedDuringWrite = false
    /// The `signedInMachines` ask (acpmux's refusal time) the sheet already showed: it shows again only for
    /// a newer ask, so a Not now whose write failed doesn't bring it back on every read.
    @ObservationIgnored private(set) var shownSignedInAsk: Double?

    /// What the app follows for the model (the Labs switch, acpmux's folder); cancelled with the model.
    @ObservationIgnored public var following: Task<Void, Never>? {
        willSet { following?.cancel() }
    }

    public init(services: JoinConsentServices) {
        self.services = services
    }

    nonisolated deinit { following?.cancel() }

    /// One read: the join status and acpmux's record.
    private struct Reading {
        /// SECURITY: the Labs switch was on when it began; only then may Mac Screen serve on it.
        var screens: Bool
        var status: JoinStatus?
        var consent: JoinConsentRecord?
        var supported: Bool?
        var unread: JoinConsentUnread?
        /// SECURITY: the record Mac Screen may serve on: nil for one another install's acpmux answered (any
        /// same-user process may bind the socket and say granted), which the page only shows.
        var gating: JoinConsentRecord? {
            if case .notProven(foreignPath: _?, _)? = unread { return nil }
            return consent
        }
    }

    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "join-consent")

    public func refresh() async {
        _ = await read()
    }

    /// Reads this Mac's join status now for Share This Mac's join default, with the Labs switch on or off;
    /// what the page shows is unchanged. Nil when not joined, the read failed, or a capture fixture stands
    /// in for the join (SECURITY: a fixture never shares a live screen).
    public func readJoinForShare() async -> JoinStatus? {
        let read = await services.status()
        shareJoin = fixtureActive() ? nil : read
        return shareJoin
    }

    /// The Labs switch turned on or off, at once and without waiting on acpmux: what was read before no
    /// longer counts, nothing is allowed until the next read (a running Mac Screen session stops when the
    /// switch turns on), a grant still on its way is never sent, and with it off a screen or control sheet closes.
    public func featureSwitched() {
        grantGate.invalidate()
        generation += 1
        status = nil
        consent = nil
        verified = nil
        consentSupported = nil
        unread = nil
        changed()
        if let ask, !offers(ask.surface) { dismissAsk() }
    }

    private enum ReadKind {
        /// A refresh or a ticket's own read.
        case plain
        /// The write's check before it sends: never applied.
        case writeCheck
        /// The write's own read after it lands.
        case afterWrite
    }

    /// Takes the next generation and reads. The result is applied, and `current` is true, only while no
    /// newer request started meanwhile and no write is in flight (a write's own read after it lands
    /// excepted); the reading comes back either way. A read started during a write takes no generation,
    /// so it never displaces the write's own read; the write reads once more for it before it ends.
    private func read(_ kind: ReadKind = .plain) async -> (reading: Reading, current: Bool) {
        let duringWrite = writing && kind != .afterWrite
        if duringWrite, kind == .plain { askedDuringWrite = true }
        if !duringWrite { generation += 1 }
        let mine = generation
        var reading = Reading(screens: enabled)
        if reading.screens { reading.status = await services.status() }
        switch await services.open() {
        case .failed(let why):
            reading.unread = why
        case .line(let line):
            reading.supported = line.supportsConsent
            if line.supportsConsent {
                reading.consent = await line.read()
                reading.unread = reading.consent == nil ? .readFailed(line.readError) : line.notProven
            } else {
                reading.unread = .unsupported
            }
            line.close()
        }
        // Labs off: a Mac acpmux says is not joined shows nothing, so its status (a process) is not read.
        if !reading.screens, reading.consent?.consentRequired != false { reading.status = await services.status() }
        // Every way the page is left without a record it may change says why, here and on the page.
        if let why = reading.unread { Self.logger.error("join consent: \(why.description, privacy: .public)") }
        guard !duringWrite, mine == generation, kind == .afterWrite || !writing else { return (reading, false) }
        apply(reading)
        return (reading, true)
    }

    private func apply(_ reading: Reading) {
        status = reading.status
        if reading.screens, let joined = reading.status { shareJoin = fixtureActive() ? nil : joined }
        consent = reading.consent
        verified = reading.screens ? reading.gating : nil
        consentSupported = reading.supported
        unread = reading.unread
        changed()
        // Its Labs switch went off, the join was read as gone, revoked or another account's, or another install here
        // answered: nothing to allow.
        let gone = reading.status?.credentialPresent == false || reading.status?.revoked == true
        if let ask, gone || !offers(ask.surface) || reading.gating?.ends(ask) == true { dismissAsk() }
        // acpmux refused a team machine for a surface still off: the first such refusal shows the sheet.
        // One of the person's other Macs asking for a workspace shows it while that ask is unanswered
        // (acpmux keeps the answer), naming the Mac when acpmux recorded it, unless the sheet already
        // showed that ask here.
        // Not for another install's record (gating nil): its Allow can never take there.
        if shown, let record = reading.gating, let surface = record.lastRefusal, !record.allows(surface) {
            if surface == .signedInMachines {
                if record.signedInMachinesAskOpen, record.lastRefusalAt != shownSignedInAsk,
                   refused(JoinConsentRefusal(requester: record.lastRefusalFrom ?? JoinConsentStrings.otherMac, surface: surface, account: record.account)) {
                    shownSignedInAsk = record.lastRefusalAt
                }
            } else {
                refused(JoinConsentRefusal(requester: JoinConsentStrings.teamMachine, surface: surface))
            }
        }
    }

    /// Turns `surface` on or off on this Mac. Returns the error to show, nil when set.
    @discardableResult
    public func set(_ surface: JoinConsentSurface, on: Bool) async -> String? {
        guard !writing else {
            Self.logger.error("join consent: \(surface.rawValue, privacy: .public) not written: another write is in flight")
            return JoinConsentStrings.busy
        }
        setWriting(true)
        defer { setWriting(false) }
        generation += 1
        askedDuringWrite = false
        // Nothing but the Labs switch moves the generation while a write is in flight (reads then take
        // none, tickets are refused, another write is busy): a grant is sent only at its own, and only
        // when no settings load came since it started.
        let mine = generation, epoch = services.settingsEpoch(), ticket = grantGate.ticket()
        if !on {
            // SECURITY: a revoke narrows at once, before acpmux answers: a running session stops now, and
            // no read that started before it (which may say granted) is applied. Its "not joined" goes too
            // (a join may have come since that read).
            consent = consent.map { $0.narrowed(surface) }
            verified = verified.map { $0.narrowed(surface) }
            changed()
        }
        let written: JoinConsentRecord?
        (lastError, written) = await write(surface, on: on, generation: mine, epoch: epoch, ticket: ticket)
        // What acpmux holds now, whichever way the write went; reads made meanwhile are never applied,
        // and when one was asked for, this reads again (until none was), so its news is not lost.
        var (reading, current) = await read(.afterWrite)
        while askedDuringWrite {
            askedDuringWrite = false
            (reading, current) = await read(.afterWrite)
        }
        // When that read fails, the switches show the record acpmux answered the write with; Mac Screen
        // still has nothing it may serve on until a read gets through.
        if current, offers(surface), reading.consent == nil, let written {
            consent = written
            changed()
        }
        // The surface the open sheet asks for was granted (from Settings, or by its own Allow): nothing is
        // left to ask.
        if on, lastError == nil, ask?.surface == surface { dismissAsk() }
        return lastError
    }

    /// The write itself: the error to show (nil when acpmux took it) and the record acpmux answered with.
    private func write(_ surface: JoinConsentSurface, on: Bool, generation mine: Int, epoch: Int,
                       ticket: JoinConsentGrantTicket) async -> (String?, JoinConsentRecord?) {
        let failed = on ? JoinConsentStrings.onFailed : JoinConsentStrings.offFailed
        // Every way it is not written says why on the page (or the sheet) and in the log: never a silent no.
        let refuse = { (text: String, why: String) -> (String?, JoinConsentRecord?) in
            Self.logger.error("join consent: \(surface.rawValue, privacy: .public) \(on ? "on" : "off", privacy: .public) not written: \(why, privacy: .public)")
            return (text, nil)
        }
        // SECURITY: the account a `signedInMachines` grant is for: the open ask's, else the one this check reads.
        var account = ask?.surface == .signedInMachines ? ask?.account : nil
        if on {
            // An on only for a joined, unrevoked Mac that offers the switch, as this read finds it (acpmux
            // checks the person itself; this keeps a grant off a Mac that shows no switches).
            let (reading, _) = await read(.writeCheck)
            guard offers(surface) else { return refuse(JoinConsentStrings.changedMeanwhile, "the Labs switch is off") }
            // An unread join status (the CLI failed) is not "not joined": it says only that this Mac could not confirm.
            guard let joinStatus = reading.status else { return refuse(failed, "this Mac's join status could not be read") }
            guard joinStatus.credentialPresent, !joinStatus.revoked else {
                return refuse(JoinConsentStrings.notJoined, joinStatus.revoked ? "this Mac's join was revoked" : "this Mac is not joined")
            }
            if surface == .signedInMachines {
                if ask?.surface != surface { account = reading.consent?.account }
                guard reading.consent?.account == account else { return refuse(JoinConsentStrings.changedMeanwhile, "this Mac is joined as another account now") }
            }
            // SECURITY: the device owner confirms every grant (Touch ID or the login password), whatever the
            // input that asked for it: an event's source fields can be forged by a process allowed to post
            // events, and a posted event can't pass this. The person-input checks before it only refuse
            // early; they never grant on their own. A Labs change or settings load meanwhile still drops
            // the grant (checked again below).
            switch await services.confirmOwner(surface) {
            case .confirmed: break
            case .cancelled: return refuse(JoinConsentStrings.confirmCancelled, "the device owner's confirm was cancelled or failed")
            case .unavailable: return refuse(JoinConsentStrings.confirmUnavailable, "this Mac can't ask for Touch ID or the login password")
            }
        }
        let line: any JoinConsentLine
        switch await services.open() {
        case .line(let opened): line = opened
        case .failed(let why): return refuse(why.pageText(macScreen: enabled), "no line to acpmux: \(why.description)")
        }
        defer { line.close() }
        // SECURITY: only the person at this Mac turns a surface on (acpmux also takes a revoke only from
        // the person's connection; the page asks no gesture for one, since it narrows).
        if on, !line.isPerson {
            let why = line.notProven ?? .notProven(foreignPath: nil, why: "not the person's")
            return refuse(why.pageText(macScreen: enabled), why.description)
        }
        guard line.supportsConsent else { return refuse(on ? JoinConsentStrings.unsupported : failed, JoinConsentUnread.unsupported.description) }
        // Joined as another account while the person confirmed: acpmux would keep the grant for that one.
        if on, surface == .signedInMachines, await line.read()?.account != account {
            return refuse(JoinConsentStrings.changedMeanwhile, "this Mac was joined as another account while it was asked")
        }
        // The Labs switch may have turned off (and on again) while the line opened: a grant is sent only
        // at its own generation, with the switch on and no settings load since it started. The line checks
        // the ticket once more as it writes, since either can change after this check.
        if on, !offers(surface) || generation != mine || services.settingsEpoch() != epoch {
            return refuse(JoinConsentStrings.changedMeanwhile, "the Labs switch or the settings changed while it was asked")
        }
        guard let written = await line.set(surface, granted: on, ticket: on ? ticket : nil) else {
            let said = line.readError
            return refuse(said.map(JoinConsentStrings.acpmuxRefused) ?? failed, "machine_consent_set failed: \(said ?? "no answer, or the settings changed as it was sent")")
        }
        return (nil, written)
    }

    private func setWriting(_ on: Bool) {
        writing = on
        if ask != nil { redraw() }
    }

    /// What the last applied read that got through allows a running Mac Screen session (no such read,
    /// nothing; a write's answer never counts). With the Labs
    /// switch off, everything, as before. With it on: a Mac acpmux reports not joined
    /// (`consentRequired: false`) serves as before, which is acpmux's own rule; any other serves View
    /// Only with Screen sharing granted and Full Control with Control granted too.
    public func permitsMacScreen(control: Bool) -> Bool {
        guard services.enabled() else { return true }
        return Self.permits(Reading(screens: true, status: status, consent: verified, supported: consentSupported), control: control)
    }

    private static func permits(_ reading: Reading, control: Bool) -> Bool {
        guard reading.screens, reading.supported == true, let consent = reading.gating else { return false }
        if consent.consentRequired == false { return true }
        return consent.screen && (!control || consent.control)
    }

    /// The reading says this Mac is joined (acpmux's word first, else the join status): only then does a
    /// refusal show the sheet, since an unjoined Mac has nothing to allow.
    private static func joined(_ reading: Reading) -> Bool {
        (reading.consent?.consentRequired ?? reading.status?.credentialPresent) == true
    }

    /// Mac Screen asks before it serves a session: the app owns it, so acpmux's gate never sees it. The
    /// ticket takes the next generation and reads; it serves only when that read is still the newest when
    /// it answers, allows it, and no write is in flight. A refusal on a Mac read as joined shows the sheet:
    /// read from acpmux's record that got through, or from the join status on an acpmux without the consent
    /// capability (which has granted nothing). A record that failed to read refuses without the sheet.
    public func allowsMacScreen(control: Bool, requester: String) async -> Bool {
        guard services.enabled() else { return true }
        guard !writing else { return false }
        let (reading, current) = await read()
        guard current, !writing else { return false }
        if Self.permits(reading, control: control) { return true }
        // Not for another install's record (gating nil): its Allow can never take, and the Mac's one ask would be spent.
        if reading.supported == false || reading.gating != nil, Self.joined(reading) {
            refused(JoinConsentRefusal(requester: requester, surface: reading.gating?.screen == true ? .control : .screen))
        }
        return false
    }

    /// acpmux refused a team machine's request with `consent_required`: the first one on this Mac
    /// shows the sheet, once. Later ones, or a screen or control one while the Labs switch is off, show nothing. A
    /// `signedInMachines` ask is asked once by acpmux, which keeps its answer per account, so it does not
    /// take or spend this Mac's one screen-or-control ask. True when the sheet showed it.
    @discardableResult
    public func refused(_ refusal: JoinConsentRefusal) -> Bool {
        let once = refusal.surface != .signedInMachines
        guard offers(refusal.surface), ask == nil, !once || !services.askShown() else { return false }
        if once { services.markAskShown() }
        ask = refusal
        askError = nil
        present(true)
        return true
    }

    /// The sheet's Deny or Allow. Allow writes through the same person path as the switch; when it does
    /// not take, the sheet stays up with the reason. While a write is in flight both buttons are disabled
    /// and a press does nothing, so a Deny never closes the sheet over a grant still landing. Not now on a
    /// `signedInMachines` ask closes the sheet at once and writes the answer (off), so acpmux asks no more.
    @discardableResult
    public func answer(allow: Bool) async -> String? {
        guard let refusal = ask, !writing else { return nil }
        guard allow, offers(refusal.surface) else {
            dismissAsk()
            if refusal.surface == .signedInMachines { return await set(.signedInMachines, on: false) }
            return nil
        }
        if let error = await set(refusal.surface, on: true) {
            guard ask == refusal else { return error }
            askError = error
            present(true)
            return error
        }
        // The grant closed it already (``set(_:on:)``).
        if ask != nil { dismissAsk() }
        return nil
    }

    /// The sheet's Allow refused an input that is not the person's own click (``JoinConsentAskPanel``):
    /// the gate stays shut, and the sheet says so instead of doing nothing. `why` goes to the log.
    public func allowRefused(why: String) {
        guard ask != nil else { return }
        Self.logger.error("join consent: the sheet's Allow refused \(why, privacy: .public)")
        askError = JoinConsentStrings.personOnly
        present(true)
    }

    func dismissAsk() {
        ask = nil
        askError = nil
        present(false)
    }
}
