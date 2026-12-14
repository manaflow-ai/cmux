public import Foundation
public import Observation
import CmuxNextWakeups
import os

/// One ask acpmux recorded for the person at this Mac (`machine_read_grant.rs`): another of their
/// machines (a Cloud VM, say) wanted to read a folder here no read grant covers, or a call it made
/// touched credentials or startup files, which only the person here may allow.
public nonisolated struct ReadGrantAsk: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        /// Allow makes a read grant of ``folder`` for the asking machine.
        case read
        /// Allow lets that one call run once.
        case owner
    }

    public let id: String
    public let kind: Kind
    /// The asking machine's hub id.
    public let machine: String
    /// Its name, when the hub's book had one.
    public let name: String?
    public let action: String
    /// The folder a read ask would grant; an owner ask's first path.
    public let folder: String
    /// An owner ask's paths.
    public let paths: [String]
    /// Unix seconds of the newest call that asked.
    public let at: Double

    public init(id: String, kind: Kind, machine: String, name: String?, action: String, folder: String, paths: [String] = [], at: Double) {
        self.id = id
        self.kind = kind
        self.machine = machine
        self.name = name
        self.action = action
        self.folder = folder
        self.paths = paths
        self.at = at
    }

    /// One entry of `_acpmux/read_grants_get`'s `asks`; nil when it is not one.
    public static func parse(_ json: [String: Any]) -> ReadGrantAsk? {
        guard let id = json["id"] as? String, let kind = (json["kind"] as? String).flatMap(Kind.init(rawValue:)),
              let machine = json["machine"] as? String, let action = json["action"] as? String,
              let folder = json["folder"] as? String else { return nil }
        return ReadGrantAsk(id: id, kind: kind, machine: machine, name: json["name"] as? String, action: action, folder: folder,
                            paths: json["paths"] as? [String] ?? [], at: (json["at"] as? NSNumber)?.doubleValue ?? 0)
    }

    /// Who asked, as the card names it.
    public var who: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? machine }
}

/// How far an Allow on a read ask reaches (`_acpmux/read_grant_answer`'s `scope`, `read-grants-scope-v1`):
/// the asked folder and everything under it, or every read that machine makes on this Mac. Owner
/// asks (credentials, startup files) are never covered by either: they ask each time.
public enum ReadGrantScope: String, Sendable {
    case folder
    case all
}

/// One standing read grant (`_acpmux/read_grants_get`'s `grants`): what another of the person's
/// machines reads here without asking. Settings > Devices > Folder Access lists them, each removable.
public nonisolated struct ReadGrantEntry: Equatable, Sendable, Identifiable {
    public let id: String
    /// The machine's hub id.
    public let machine: String
    public let name: String?
    /// The folder the grant covers, with everything under it; the root for an all-reads grant.
    public let folder: String
    /// Every read that machine makes, not one folder.
    public let all: Bool

    public init(id: String, machine: String, name: String?, folder: String, all: Bool) {
        self.id = id
        self.machine = machine
        self.name = name
        self.folder = folder
        self.all = all
    }

    /// One entry of `_acpmux/read_grants_get`'s `grants`; nil when it is not one.
    public static func parse(_ json: [String: Any]) -> ReadGrantEntry? {
        guard let id = json["id"] as? String, let machine = json["machine"] as? String, let folder = json["folder"] as? String
        else { return nil }
        return ReadGrantEntry(id: id, machine: machine, name: json["name"] as? String, folder: folder, all: json["all"] as? Bool ?? false)
    }

    /// The machine, as the list names it.
    public var who: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? machine }
}

/// One `_acpmux/read_grants_get`: the pending asks, the standing grants, and whether this acpmux takes an
/// Allow All Reads (`read-grants-scope-v1`).
public struct ReadGrantsRead: Sendable {
    public var asks: [ReadGrantAsk]
    public var grants: [ReadGrantEntry]
    public var allowsAll: Bool

    public init(asks: [ReadGrantAsk], grants: [ReadGrantEntry] = [], allowsAll: Bool = false) {
        self.asks = asks
        self.grants = grants
        self.allowsAll = allowsAll
    }
}

/// The calls the card makes on this Mac's acpmux (a person-proven line, `read-grants-v1`), so tests run
/// it with fakes. Every call runs on the main actor.
public struct ReadGrantAskServices {
    /// `_acpmux/read_grants_get`; nil when the read failed or no proven line answered.
    public var read: @MainActor () async -> ReadGrantsRead?
    /// `_acpmux/read_grant_answer {id, allow, scope}`: whether acpmux took it.
    public var answer: @MainActor (_ id: String, _ allow: Bool, _ scope: ReadGrantScope) async -> Bool
    /// `_acpmux/read_grant_revoke {id}`: whether acpmux took it. Only narrows, so it needs no owner check.
    public var revoke: @MainActor (_ id: String) async -> Bool
    /// SECURITY: Touch ID or the login password before an Allow is sent; nothing is sent otherwise.
    public var confirmOwner: @MainActor (ReadGrantAsk, ReadGrantScope) async -> JoinConsentConfirm

    public init(read: @escaping @MainActor () async -> ReadGrantsRead?,
                answer: @escaping @MainActor (String, Bool, ReadGrantScope) async -> Bool,
                revoke: @escaping @MainActor (String) async -> Bool = { _ in false },
                confirmOwner: @escaping @MainActor (ReadGrantAsk, ReadGrantScope) async -> JoinConsentConfirm) {
        self.read = read
        self.answer = answer
        self.revoke = revoke
        self.confirmOwner = confirmOwner
    }
}

/// The card for the person's other machines' asks to this Mac (Leo, 2026-12-05: "the mcp thing is
/// actually the proper scope for when the agent wants to access stuff on your mac that it didnt
/// already get sync'd up"). acpmux keeps the asks and makes the grant; this only shows the oldest
/// pending ask, one at a time, and sends the person's answer. A read of acpmux follows each change in its
/// consent folder (the app's watch), never a poll.
@MainActor @Observable
public final class ReadGrantAskModel {
    /// The ask the card shows; nil while it is hidden.
    public private(set) var ask: ReadGrantAsk?
    /// Why the last Allow did not take; the card stays up showing it.
    public private(set) var askError: String?
    /// The standing grants, for Settings > Devices > Folder Access (Leo, 2026-12-13: "these are whitelisted
    /// files/folders and you dont have to keep asking").
    public private(set) var grants: [ReadGrantEntry] = []
    /// This acpmux takes Allow All Reads: the card offers it.
    public private(set) var allowsAll = false
    /// An answer is in flight: the card's buttons are disabled.
    public private(set) var writing = false
    /// Shows and hides the card; the app sets the panel, tests record it.
    @ObservationIgnored public var present: @MainActor (Bool) -> Void = { _ in }
    /// Redraws a showing card (its buttons follow ``writing``).
    @ObservationIgnored public var redraw: @MainActor () -> Void = {}
    @ObservationIgnored let services: ReadGrantAskServices
    /// Asks answered in this run: never shown again, even before acpmux drops them (acpmux also keeps a
    /// Not now's folder quiet for a while, so the agent's retry does not ask again at once).
    @ObservationIgnored private var dismissed: Set<String> = []
    /// What the app follows for the model (acpmux's folder); cancelled with the model.
    @ObservationIgnored public var following: Task<Void, Never>? {
        willSet { following?.cancel() }
    }

    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "read-grant-ask")

    public init(services: ReadGrantAskServices) {
        self.services = services
    }

    nonisolated deinit { following?.cancel() }

    /// Reads acpmux's asks and shows the oldest one not yet answered; hides the card when none is left.
    public func refresh() async {
        guard !writing, let read = await services.read() else { return }
        guard !writing else { return }
        if grants != read.grants { grants = read.grants }
        if allowsAll != read.allowsAll { allowsAll = read.allowsAll }
        let next = read.asks.filter { !dismissed.contains($0.id) }.min { $0.at < $1.at }
        if next?.id != ask?.id { askError = nil }
        ask = next
        present(next != nil)
    }

    /// The person's answer to the card. Allow asks for the device owner first (Touch ID or the login
    /// password); Not now drops the ask. `scope` is how far a read Allow reaches (Always Allow This Folder
    /// or Allow All Reads). Answers the error shown, nil when it took.
    @discardableResult
    public func answer(allow: Bool, scope: ReadGrantScope = .folder) async -> String? {
        guard let shown = ask, !writing else { return nil }
        writing = true
        redraw()
        defer {
            writing = false
            redraw()
        }
        if allow {
            switch await services.confirmOwner(shown, scope) {
            case .confirmed: break
            case .cancelled: return refuse(ReadGrantAskStrings.confirmCancelled)
            case .unavailable: return refuse(ReadGrantAskStrings.confirmUnavailable)
            }
        }
        guard await Self.sendAnswer(shown.id, allow, scope, services.answer) else {
            Self.logger.error("read grant ask: acpmux did not take the answer after \(Self.answerAttempts) attempts")
            return refuse(ReadGrantAskStrings.notTaken)
        }
        dismissed.insert(shown.id)
        ask = nil
        askError = nil
        present(false)
        writing = false
        await refresh()
        return nil
    }

    /// Removes a standing grant (Settings > Devices > Folder Access): that machine asks again. Answers
    /// whether acpmux took it; the list follows from the next read either way.
    @discardableResult
    public func revoke(_ id: String) async -> Bool {
        let took = await services.revoke(id)
        if took { grants.removeAll { $0.id == id } }
        await refresh()
        return took
    }

    /// Allow was pressed by something other than the person's own click: nothing is sent.
    public func allowRefused(why: String) {
        guard ask != nil else { return }
        Self.logger.error("read grant ask: Allow refused \(why, privacy: .public)")
        askError = JoinConsentStrings.personOnly
        redraw()
    }

    /// Attempts at handing the answer to acpmux before the card says it was not saved.
    static let answerAttempts = 4

    /// Hands the answer to acpmux, retrying on its own with jittered backoff (0.25 s doubling, up to 4 attempts):
    /// a person never has to press the same button twice because one write was dropped.
    static func sendAnswer(_ id: String, _ allow: Bool, _ scope: ReadGrantScope,
                           _ send: @MainActor (String, Bool, ReadGrantScope) async -> Bool) async -> Bool {
        var backoff = Backoff(initial: .milliseconds(250), maximum: .seconds(2), jitter: 0.5)
        for attempt in 1...answerAttempts {
            if await send(id, allow, scope) { return true }
            guard attempt < answerAttempts else { break }
            do { try await backoff.wait(owner: "read-grant-ask.answer") } catch { break }
        }
        return false
    }

    private func refuse(_ message: String) -> String {
        askError = message
        return message
    }
}

/// The card's words.
public struct ReadGrantAskStrings {
    public init() {}
    public static func title(_ ask: ReadGrantAsk) -> String {
        switch ask.kind {
        case .read: String(localized: "readGrantAsk.title.read", defaultValue: "\(ask.who) wants to read a folder on this Mac")
        case .owner: String(localized: "readGrantAsk.title.owner", defaultValue: "\(ask.who) wants to use a protected file on this Mac")
        }
    }

    public static func lines(_ ask: ReadGrantAsk, allowsAll: Bool = false) -> [String] {
        switch ask.kind {
        case .read:
            [(ask.folder as NSString).abbreviatingWithTildeInPath,
             allowsAll
                 ? String(localized: "readGrantAsk.note.readAll", defaultValue: "Always Allow This Folder lets it read, list and search this folder and everything in it without asking again. Allow All Reads does that for every folder. It cannot change anything. Remove either in Settings > Devices > Folder Access.")
                 : String(localized: "readGrantAsk.note.read", defaultValue: "Always Allow This Folder lets it read, list and search this folder and everything in it without asking again. It cannot change anything. Remove it in Settings > Devices > Folder Access.")]
        case .owner:
            [ask.action + " " + (ask.paths.isEmpty ? [ask.folder] : ask.paths).map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: ", "),
             String(localized: "readGrantAsk.note.owner", defaultValue: "This touches credentials or startup files. Allow lets this one call run once, within 10 minutes.")]
        }
    }

    public static let allow = String(localized: "readGrantAsk.allowFolder", defaultValue: "Always Allow This Folder")
    public static let allowAll = String(localized: "readGrantAsk.allowAll", defaultValue: "Allow All Reads")
    public static let allowOnce = String(localized: "readGrantAsk.allowOnce", defaultValue: "Allow Once")
    public static let notNow = String(localized: "readGrantAsk.notNow", defaultValue: "Not Now")
    public static let confirmReason = String(localized: "readGrantAsk.confirmReason", defaultValue: "let another of your machines read files on this Mac")
    public static let confirmReasonAll = String(localized: "readGrantAsk.confirmReasonAll", defaultValue: "let another of your machines read any folder on this Mac")
    public static let revokeFailed = String(localized: "readGrantAsk.revokeFailed", defaultValue: "cmux could not remove it. Try again.")
    public static let confirmCancelled = String(localized: "readGrantAsk.confirmCancelled", defaultValue: "Not allowed: the confirm was cancelled.")
    public static let confirmUnavailable = String(localized: "readGrantAsk.confirmUnavailable", defaultValue: "This Mac can't ask for Touch ID or your password, so nothing was allowed.")
    public static let notTaken = String(localized: "readGrantAsk.notTaken", defaultValue: "cmux could not save your answer, so nothing was allowed. The request stays open here.")
}
