public import Foundation
public import Observation
import CmuxNextCompat
import CmuxNextWakeups

/// What ``PairingTicketsModel`` asks of the app: this Mac's acpmux over a line proven as the person, and
/// the pasteboard.
public struct PairingTicketsServices {
    /// `_acpmux/pair_list`; nil when it failed.
    public var list: @MainActor () async -> PairingRecords?
    /// `_acpmux/pair_ticket_new` for one client computer, living ``PairingTicketsModel/lifetime``; nil when acpmux
    /// made none.
    public var make: @MainActor (_ seconds: Int) async -> PairingTicketMade?
    /// `_acpmux/pair_revoke`; false when it failed.
    public var revoke: @MainActor (_ id: String) async -> Bool
    /// Copies the join line, marked so clipboard managers do not keep it.
    public var copyConcealed: @MainActor (String) -> Void
    /// Takes the copied join line off the pasteboard, when the pasteboard still holds it.
    public var clearCopied: @MainActor () -> Void
    public var now: @MainActor () -> Date

    public init(list: @escaping @MainActor () async -> PairingRecords?, make: @escaping @MainActor (Int) async -> PairingTicketMade?,
                revoke: @escaping @MainActor (String) async -> Bool, copyConcealed: @escaping @MainActor (String) -> Void,
                clearCopied: @escaping @MainActor () -> Void = {}, now: @escaping @MainActor () -> Date = { Date() }) {
        self.list = list
        self.make = make
        self.revoke = revoke
        self.copyConcealed = copyConcealed
        self.clearCopied = clearCopied
        self.now = now
    }

    /// Over `call`, one request on the app's person-proof line to this Mac's acpmux (nil when it was refused or
    /// did not answer). acpmux itself takes a new ticket only from the person where the app runs. `revoked`
    /// runs after a revoke acpmux took: the device list shows paired computers too.
    public init(call: @escaping @MainActor (_ method: String, _ params: [String: Any]) async -> [String: Any]?,
                copyConcealed: @escaping @MainActor (String) -> Void, clearCopied: @escaping @MainActor () -> Void, revoked: @escaping @MainActor () async -> Void) {
        self.init(
            list: { await call("_acpmux/pair_list", [:]).flatMap(PairingRecords.init) },
            make: { await call("_acpmux/pair_ticket_new", ["role": "client", "ttlSeconds": $0]).flatMap(PairingTicketMade.init) },
            revoke: { id in
                guard await call("_acpmux/pair_revoke", ["id": id]) != nil else { return false }
                await revoked()
                return true
            },
            copyConcealed: copyConcealed, clearCopied: clearCopied)
    }
}

/// Settings > Devices' pairing tickets: the person makes a one-time ticket for one other computer, sees
/// every ticket and credential that lets a computer in, and revokes any of them. acpmux takes a new
/// ticket only from the person where the app runs, so the command line sends the person here.
///
/// SECURITY: the ticket is a secret and the page never gets it. The host copies the join line itself, and
/// the page learns only that it did, until when the ticket works, and what the other computer needs.
@MainActor @Observable
public final class PairingTicketsModel {
    /// How long a ticket made here works.
    public nonisolated static let lifetime = 15 * 60
    /// How often the list is read while a copied ticket works, to see its use (acpmux sends no event for it).
    nonisolated static let checkEvery = 15

    @ObservationIgnored private let services: PairingTicketsServices
    private var records: PairingRecords?
    /// The last ticket made here: its id, its end and the port to forward, never its secret.
    private var made: (id: String, expires: Date, port: Int?)?
    /// The ticket whose line this model copied and has not cleared yet, and its end.
    private var copied: (id: String, expires: Date)?
    /// The next look at the copied ticket; it runs only while there is one.
    @ObservationIgnored private let check: DemandTimer
    private var lastError: String?
    /// A ticket is being made: a second click makes no second one.
    private var making = false

    public init(services: PairingTicketsServices, clock: any Clock<Duration> = ContinuousClock()) {
        self.services = services
        check = DemandTimer(owner: "devices.pairing-ticket-copied", clock: clock)
    }

    public func refresh() async {
        let before = copied?.id
        let read = await services.list()
        if let read { records = read }
        // A list asked for before the ticket was made does not have it yet: it says nothing.
        clearEndedCopy(copied?.id == before ? read : nil)
    }

    /// The copied line is a secret only while its ticket works: when the ticket is over, or `read` (nil: the
    /// list was not read) no longer has it open, the line leaves the pasteboard. Else it looks again soon.
    private func clearEndedCopy(_ read: PairingRecords?) {
        guard let copied else { return }
        let left = copied.expires.timeIntervalSince(services.now())
        guard left > 0, read.map({ $0.tickets.contains { $0.id == copied.id } }) ?? true else { return clearCopy() }
        check.schedule(after: .seconds(min(left, Double(Self.checkEvery)))) { @MainActor [weak self] in await self?.refresh() }
    }

    private func clearCopy() {
        copied = nil
        check.cancel()
        services.clearCopied()
    }

    /// Makes one ticket and copies its join line. The caller proved the person's own click. Returns the
    /// error to show, nil when the line is on the pasteboard.
    public func make() async -> String? {
        guard !making else { return nil }
        making = true
        defer { making = false }
        guard let ticket = await services.make(Self.lifetime) else {
            made = nil
            lastError = PairingTicketsStrings.makeFailed
            return lastError
        }
        services.copyConcealed(ticket.joinLine)
        made = (ticket.id, ticket.expires, ticket.forwardedPort)
        copied = (ticket.id, ticket.expires)
        lastError = nil
        // Listed at once, so a failed read after it neither hides the ticket nor its notice.
        records = PairingRecords(tickets: (records?.tickets ?? []) + [.init(id: ticket.id, role: "client", label: nil, expires: ticket.expires)],
                                 credentials: records?.credentials ?? [])
        await refresh()
        return nil
    }

    /// Ends a ticket, or a computer's credential with its open connections. It only narrows, so any click may.
    public func revoke(_ id: String) async -> String? {
        let revoked = await services.revoke(id)
        lastError = revoked ? nil : PairingTicketsStrings.revokeFailed
        if revoked, copied?.id == id { clearCopy() }
        await refresh()
        return lastError
    }

    /// The `devices_pairing` host list, every text localized here.
    public func pageData() -> Data? {
        let now = services.now()
        let tickets = (records?.tickets ?? []).filter { $0.expires > now }
        // The notice ends with its ticket: used, revoked or over.
        let notice = made.flatMap { made in tickets.contains { $0.id == made.id } ? made : nil }
        let rows = tickets.map { ticket in
            PairingPage.Row(id: ticket.id, kind: "ticket", title: ticket.label ?? PairingTicketsStrings.ticket,
                            subtitle: [PairingTicketsStrings.role(ticket.role), PairingTicketsStrings.open(until: ticket.expires)].joined(separator: " · "))
        } + (records?.credentials ?? []).map { credential in
            PairingPage.Row(id: credential.id, kind: "credential", title: credential.name,
                            subtitle: [PairingTicketsStrings.role(credential.role), AddDeviceStrings.state(credential.connected ? "connected" : "offline")].joined(separator: " · "))
        }
        let page = PairingPage(
            title: PairingTicketsStrings.title, help: PairingTicketsStrings.help(minutes: Self.lifetime / 60), makeTitle: PairingTicketsStrings.make,
            made: notice.map { PairingTicketsStrings.made(until: $0.expires, port: $0.port) }, busy: making, error: lastError,
            listTitle: PairingTicketsStrings.list, empty: records == nil ? PairingTicketsStrings.unread : PairingTicketsStrings.empty,
            revokeTitle: PairingTicketsStrings.revoke, revokeConfirmTitle: PairingTicketsStrings.revokeConfirm,
            revokeHelp: PairingTicketsStrings.revokeHelp, rows: rows)
        return try? JSONCoders.encodeSnakeCase(page)
    }
}

/// The JSON shape of ``PairingTicketsModel/pageData()``.
private nonisolated struct PairingPage: Encodable {
    struct Row: Encodable {
        var id, kind, title, subtitle: String
    }

    var title, help, makeTitle: String
    var made: String?
    var busy: Bool
    var error: String?
    var listTitle, empty, revokeTitle, revokeConfirmTitle, revokeHelp: String
    var rows: [Row]
}
