import Foundation
public import Observation
import CmuxNextSettings
import CmuxNextWakeups
import os

/// One ask acpmux recorded for the person at this Mac (`machine_read_grant.rs`): another of their
/// machines (a Cloud VM, say) wanted to read a folder here no read grant covers, or a call it made
/// touched credentials or startup files, which only the person here may allow. Or the app on another
/// computer answered Trust for a chat's folder here (`trust_ask.rs`), which counts once allowed here.
public nonisolated struct ReadGrantAsk: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        /// Allow makes a read grant of ``folder`` for the asking machine.
        case read
        /// Allow lets that one call run once.
        case owner
        /// Allow trusts ``folder``: agents work there. The asking computer is not proven, so the card
        /// names none.
        case trust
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

/// The calls the card makes on this Mac's acpmux (a person-proven line, `read-grants-v1`), so tests run
/// it with fakes. Every call runs on the main actor.
public struct ReadGrantAskServices {
    /// `_acpmux/read_grants_get`'s asks; nil when the read failed or no proven line answered.
    public var asks: @MainActor () async -> [ReadGrantAsk]?
    /// `_acpmux/read_grant_answer {id, allow}`: whether acpmux took it.
    public var answer: @MainActor (_ id: String, _ allow: Bool) async -> Bool
    /// SECURITY: Touch ID or the login password before an Allow is sent; nothing is sent otherwise.
    public var confirmOwner: @MainActor (ReadGrantAsk) async -> JoinConsentConfirm

    public init(asks: @escaping @MainActor () async -> [ReadGrantAsk]?, answer: @escaping @MainActor (String, Bool) async -> Bool,
                confirmOwner: @escaping @MainActor (ReadGrantAsk) async -> JoinConsentConfirm) {
        self.asks = asks
        self.answer = answer
        self.confirmOwner = confirmOwner
    }
}

/// The card for the person's other machines' asks to this Mac (Leo, 2026-12-05: "the mcp thing is
/// actually the proper scope for when the agent wants to access stuff on your mac that it didnt
/// already get sync'd up"). acpmux keeps the asks and makes the grant; this only shows the oldest
/// pending ask, one at a time, and sends the person's answer. A read of acpmux follows each change in its
/// consent folder (the app's watch); only while acpmux does not answer for a question it wrote is it asked
/// again, slower each time.
@MainActor @Observable
public final class ReadGrantAskModel {
    /// The ask the card shows; nil while it is hidden.
    public private(set) var ask: ReadGrantAsk?
    /// Why the last Allow did not take; the card stays up showing it.
    public private(set) var askError: String?
    /// An answer is in flight: the card's buttons are disabled.
    public private(set) var writing = false
    /// Shows and hides the card; the app sets the panel, tests record it.
    @ObservationIgnored public var present: @MainActor (Bool) -> Void = { _ in }
    /// Redraws a showing card (its buttons follow ``writing``).
    @ObservationIgnored public var redraw: @MainActor () -> Void = {}
    @ObservationIgnored let services: ReadGrantAskServices
    @ObservationIgnored var ownerPause = OwnerQuestionPause()
    /// How the last device owner question said no (``answerByOwner()`` waits by it).
    @ObservationIgnored var ownerNo: JoinConsentConfirm?
    /// Asks answered Not now in this run: never shown again, even before acpmux drops them.
    @ObservationIgnored private var dismissed: Set<String> = []
    /// What the app follows for the model (acpmux's folder); cancelled with the model.
    @ObservationIgnored public var following: Task<Void, Never>? {
        willSet { following?.cancel() }
    }

    /// The read of the person's last return (``personCameBack()``); the next one takes its place.
    @ObservationIgnored private var returning: Task<Void, Never>? {
        willSet { returning?.cancel() }
    }

    @ObservationIgnored private let pace: ClosedRange<Duration>
    /// 0.25 s doubling to 4 s.
    static let pace: ClosedRange<Duration> = .milliseconds(250)...(.seconds(4))

    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "read-grant-ask")

    public convenience init(services: ReadGrantAskServices) { self.init(services: services, pace: Self.pace) }

    /// `pace`: the wait between the first reads of acpmux (tests pass a short one).
    init(services: ReadGrantAskServices, pace: ClosedRange<Duration>) {
        self.services = services
        self.pace = pace
    }

    nonisolated deinit {
        following?.cancel()
        returning?.cancel()
    }

    /// Reads acpmux's asks and shows the oldest one not yet answered; hides the card when none is left.
    /// Returns false when acpmux did not answer.
    @discardableResult
    public func refresh() async -> Bool {
        guard !writing else { return true }
        guard let asks = await Self.readAsks(services.asks, pace) else { return false }
        show(asks)
        return true
    }

    private func show(_ asks: [ReadGrantAsk]) {
        guard !writing else { return }
        let next = asks.filter { !dismissed.contains($0.id) }.min { $0.at < $1.at }
        if next?.id != ask?.id { askError = nil }
        ask = next
        present(next != nil)
    }

    /// The person came back to cmux (its activation): reads once more, so a question whose own reads all failed
    /// (acpmux was down) shows then. Does not wait: the app's activation work goes on.
    public func personCameBack() {
        // task-owner: the model, one at a time; ends with its reads (``readAttempts``)
        returning = Task { [weak self] in await self?.refresh() }
    }

    /// The person's answer to the card. Allow asks for the device owner first (Touch ID or the login
    /// password); Not now drops the ask. Answers the error shown, nil when it took.
    @discardableResult
    public func answer(allow: Bool) async -> String? {
        guard let shown = ask, !writing else { return nil }
        writing = true
        redraw()
        defer {
            writing = false
            redraw()
        }
        if allow {
            let owner = await services.confirmOwner(shown)
            ownerNo = owner
            switch owner {
            case .confirmed: break
            case .cancelled: return refuse(ReadGrantAskStrings.confirmCancelled)
            case .failed, .takenAway: return refuse(JoinConsentStrings.confirmFailed)
            case .unavailable: return refuse(ReadGrantAskStrings.confirmUnavailable)
            }
        }
        guard await Self.sendAnswer(shown.id, allow, services.answer) else {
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

    /// Allow was pressed by something other than the person's own click: nothing is sent.
    public func allowRefused(why: String, saying text: String? = nil) {
        guard ask != nil else { return }
        Self.logger.error("read grant ask: Allow refused \(why, privacy: .public)")
        askError = text ?? JoinConsentStrings.personOnly
        redraw()
    }

    /// Attempts at handing the answer to acpmux before the card says it was not saved.
    static let answerAttempts = 4

    /// Hands the answer to acpmux, retrying on its own with jittered backoff (0.25 s doubling, up to 4 attempts):
    /// a person never has to press the same button twice because one write was dropped.
    static func sendAnswer(_ id: String, _ allow: Bool,
                           _ send: @MainActor (String, Bool) async -> Bool) async -> Bool {
        var backoff = Backoff(initial: .milliseconds(250), maximum: .seconds(2), jitter: 0.5)
        for attempt in 1...answerAttempts {
            if await send(id, allow) { return true }
            guard attempt < answerAttempts else { break }
            do { try await backoff.wait(owner: "read-grant-ask.answer") } catch { break }
        }
        return false
    }

    /// Reads of acpmux before a refresh gives up: the next change of the folder, or the person coming back to cmux
    /// (``personCameBack()``), reads again.
    static let readAttempts = 6

    /// acpmux's asks, read again with jittered backoff (``pace``) while it does not answer: it may be
    /// starting, and no other event would come for a question it wrote already.
    static func readAsks(_ read: @MainActor () async -> [ReadGrantAsk]?, _ pace: ClosedRange<Duration>) async -> [ReadGrantAsk]? {
        var backoff = Backoff(initial: pace.lowerBound, maximum: pace.upperBound, jitter: 0.5)
        for attempt in 1...readAttempts {
            if let asks = await read() { return asks }
            guard attempt < readAttempts else { break }
            do { try await backoff.wait(owner: "read-grant-ask.read") } catch { return nil }
        }
        logger.error("read grant ask: acpmux did not answer \(readAttempts) reads")
        return nil
    }

    /// Reads on, one wait after the other with jittered backoff from `pace`'s end up to a minute, until acpmux answers;
    /// `waits` says whether it still has anything to ask. Holds no model: it ends with the task that runs it.
    static func readSlowly(_ read: @MainActor () async -> [ReadGrantAsk]?, _ pace: ClosedRange<Duration>,
                           while waits: () async -> Bool) async -> [ReadGrantAsk]? {
        var backoff = Backoff(initial: pace.upperBound, maximum: .seconds(60), jitter: 0.5)
        while await waits() {
            do { try await backoff.wait(owner: "read-grant-ask.read-slow") } catch { return nil }
            if let asks = await read() { return asks }
        }
        return nil
    }

    /// Follows `changes`, one read for each. acpmux can need longer to start than ``readAsks(_:_:)`` waits, and no other
    /// event comes for a question it wrote before: while `waits` says it wrote one, the reads go on, slowly.
    func follow(_ changes: @escaping @Sendable () async -> AsyncStream<Void>, waits: @escaping @Sendable () async -> Bool) {
        let read = services.asks, pace = pace
        // task-owner: the model's `following`, cancelled with it; one read per folder burst
        following = Task { [weak self] in
            for await _ in await changes() {
                guard !Task.isCancelled, let answered = await self?.refresh() else { return }
                if !answered, let asks = await Self.readSlowly(read, pace, while: waits) { self?.show(asks) }
            }
        }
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
        case .read: String(localized: "readGrantAsk.title.read", defaultValue: "\(plain(ask.who)) wants to read a folder on this Mac")
        case .owner: String(localized: "readGrantAsk.title.owner", defaultValue: "\(plain(ask.who)) wants to use a protected file on this Mac")
        case .trust: String(localized: "readGrantAsk.title.trust", defaultValue: "Trust this folder for a chat from another computer?")
        }
    }

    public static func lines(_ ask: ReadGrantAsk) -> [String] {
        switch ask.kind {
        case .read:
            [shown(ask.folder),
             String(localized: "readGrantAsk.note.read", defaultValue: "Allow lets it read, list and search this folder until you revoke it (cmux mac revoke). It cannot change anything.")]
        case .owner:
            [plain(ask.action) + " " + (ask.paths.isEmpty ? [ask.folder] : ask.paths).map(shown).joined(separator: ", "),
             String(localized: "readGrantAsk.note.owner", defaultValue: "This touches credentials or startup files. Allow lets this one call run once, within 10 minutes.")]
        case .trust:
            [shown(ask.folder),
             String(localized: "readGrantAsk.note.trust", defaultValue: "Someone using cmux on another computer that can reach this Mac chose Trust. Allow lets agents run commands and change files in this folder.")]
        }
    }

    /// A path as the card names it: from `~`, the home folder itself in full (`~` alone says little), with every
    /// character that draws nothing or changes how the rest draws written out (``plain(_:)``).
    static func shown(_ path: String) -> String {
        let short = (path as NSString).abbreviatingWithTildeInPath
        return plain(short == "~" || short == "~/" ? path : short)
    }

    /// SECURITY: a name another program chose, as one line that reads as it is. A line break, a
    /// bidirectional mark or another invisible character is written as `\u{202E}`, so a folder
    /// cannot look like another one or add a line to the card.
    static func plain(_ name: String) -> String {
        name.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            default: String(scalar)
            }
        }.joined()
    }

    public static let allow = String(localized: "readGrantAsk.allow", defaultValue: "Allow")
    public static let allowOnce = String(localized: "readGrantAsk.allowOnce", defaultValue: "Allow Once")
    public static let notNow = String(localized: "readGrantAsk.notNow", defaultValue: "Not Now")
    public static let confirmReason = String(localized: "readGrantAsk.confirmReason", defaultValue: "let another of your machines read files on this Mac")
    /// What Allow does, for the Touch ID or password prompt.
    public static func confirm(_ ask: ReadGrantAsk) -> String {
        guard ask.kind == .trust else { return confirmReason }
        return String(localized: "readGrantAsk.confirmTrustReason", defaultValue: "let agents work in \(shown(ask.folder))")
    }
    public static let confirmCancelled = String(localized: "readGrantAsk.confirmCancelled", defaultValue: "Not allowed: the confirm was cancelled.")
    public static let confirmUnavailable = String(localized: "readGrantAsk.confirmUnavailable", defaultValue: "This Mac can't ask for Touch ID or your password, so nothing was allowed.")
    public static let notTaken = String(localized: "readGrantAsk.notTaken", defaultValue: "cmux could not save your answer, so nothing was allowed. The request stays open here.")
}
