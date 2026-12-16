import Foundation
import Observation

// Settings → Chief → Phone Number (plans/cmux-next/chief-phone-call-DESIGN.md, sections 3.1 and 5): the
// wire shapes of `/v1/me/chief-phone`, the service the page talks to, the page's states as one pure
// mapping, and the observable model. Foundation only: the views are in CmuxMobileSettings, the live
// service in CmuxMobileLive, the DEBUG stand-in in CmuxMobileShell.

/// `GET /v1/me/chief-phone`: the account's Chief number, its owner, the Mac and the recent calls.
public struct ChiefPhoneStatus: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case off, provisioning, active, paused
    }

    /// The phone allowed to call: the service only ever sends it masked.
    public struct Owner: Codable, Equatable, Sendable {
        public var numberMasked: String
        public var verified: Bool

        public init(numberMasked: String, verified: Bool) {
            self.numberMasked = numberMasked
            self.verified = verified
        }

        enum CodingKeys: String, CodingKey {
            case numberMasked = "number_masked"
            case verified
        }
    }

    /// A pending owner check: the code the owner types after calling the Chief's number from their phone.
    public struct Verify: Codable, Equatable, Sendable {
        public var code: String
        /// ISO 8601.
        public var expiresAt: String

        public init(code: String, expiresAt: String) {
            self.code = code
            self.expiresAt = expiresAt
        }

        public var expiresDate: Date? { ChiefPhoneStatus.parseDate(expiresAt) }

        enum CodingKeys: String, CodingKey {
            case code
            case expiresAt = "expires_at"
        }
    }

    public struct Mac: Codable, Equatable, Sendable {
        public var online: Bool
        public var reason: String?

        public init(online: Bool, reason: String? = nil) {
            self.online = online
            self.reason = reason
        }
    }

    public struct Voicemail: Codable, Equatable, Sendable {
        public var waiting: Int

        public init(waiting: Int) {
            self.waiting = waiting
        }
    }

    /// One call in the recent list.
    public struct Call: Codable, Equatable, Sendable, Identifiable {
        public enum Kind: String, Codable, Sendable {
            case answered, voicemail, refused, missed

            /// A kind a newer service adds reads as missed rather than failing the whole list.
            public init(from decoder: any Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = Kind(rawValue: raw) ?? .missed
            }
        }

        public var id: String
        /// ISO 8601.
        public var at: String
        public var kind: Kind
        public var seconds: Int

        public init(id: String, at: String, kind: Kind, seconds: Int) {
            self.id = id
            self.at = at
            self.kind = kind
            self.seconds = seconds
        }

        public var date: Date? { ChiefPhoneStatus.parseDate(at) }
    }

    /// Whether a carrier is set up at all; false makes the page say calls aren't set up.
    public var configured: Bool
    /// `sim` or the live carrier; never shown to the person.
    public var provider: String?
    public var state: State
    /// E.164.
    public var number: String?
    public var owner: Owner?
    public var verify: Verify?
    public var mac: Mac
    public var voicemail: Voicemail
    public var recent: [Call]

    public init(configured: Bool, provider: String? = nil, state: State, number: String? = nil, owner: Owner? = nil,
                verify: Verify? = nil, mac: Mac = Mac(online: false), voicemail: Voicemail = Voicemail(waiting: 0),
                recent: [Call] = []) {
        self.configured = configured
        self.provider = provider
        self.state = state
        self.number = number
        self.owner = owner
        self.verify = verify
        self.mac = mac
        self.voicemail = voicemail
        self.recent = recent
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        configured = try c.decode(Bool.self, forKey: .configured)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        state = try c.decodeIfPresent(State.self, forKey: .state) ?? .off
        number = try c.decodeIfPresent(String.self, forKey: .number)
        owner = try c.decodeIfPresent(Owner.self, forKey: .owner)
        verify = try c.decodeIfPresent(Verify.self, forKey: .verify)
        mac = try c.decodeIfPresent(Mac.self, forKey: .mac) ?? Mac(online: false)
        voicemail = try c.decodeIfPresent(Voicemail.self, forKey: .voicemail) ?? Voicemail(waiting: 0)
        recent = try c.decodeIfPresent([Call].self, forKey: .recent) ?? []
    }

    enum CodingKeys: String, CodingKey {
        case configured, provider, state, number, owner, verify, mac, voicemail, recent
    }

    static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    /// An ISO 8601 stamp, as the service writes them.
    public static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

/// `GET /v1/me/chief-phone/voicemails`: one recording waiting for the Mac.
public struct ChiefPhoneVoicemail: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var at: String
    public var seconds: Int
    public var fromMasked: String

    public init(id: String, at: String, seconds: Int, fromMasked: String) {
        self.id = id
        self.at = at
        self.seconds = seconds
        self.fromMasked = fromMasked
    }

    enum CodingKeys: String, CodingKey {
        case id, at, seconds
        case fromMasked = "from_masked"
    }
}

/// Why a Chief phone request failed, in the words the page shows (CmuxMobileSettings localizes each).
public enum ChiefPhoneProblem: Error, Equatable, Sendable {
    /// `409 chief_phone.has_number`: one number per account.
    case hasNumber
    /// `503 chief_phone.not_configured`: no carrier is set up.
    case notConfigured
    /// `429`: too many numbers today, or too many verification starts this hour.
    case rateLimited
    /// The owner number the person typed isn't a phone number.
    case invalidNumber
    /// This iPhone has no network.
    case offline
    /// The service is down, or doesn't have the route yet.
    case unavailable
    /// The service's own sentence.
    case message(String)

    /// The problem for a failed HTTP answer (`status`, the envelope's `code` and `message`).
    public static func from(status: Int, code: String, message: String) -> ChiefPhoneProblem {
        switch (status, code) {
        case (_, "chief_phone.has_number"), (409, _): return .hasNumber
        case (_, "chief_phone.not_configured"): return .notConfigured
        case (429, _), (_, "rate_limited"): return .rateLimited
        case (_, "chief_phone.invalid_number"), (_, "invalid_number"): return .invalidNumber
        case (404, _), (500..., _), (0, _): return .unavailable
        default: return UserFacingError.isProse(message) ? .message(message.trimmingCharacters(in: .whitespacesAndNewlines)) : .unavailable
        }
    }

    /// The problem for a transport error (no answer from the service).
    public static func from(urlError code: URLError.Code) -> ChiefPhoneProblem {
        switch code {
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: .offline
        default: .unavailable
        }
    }
}

/// The service behind Settings → Chief → Phone Number. Every method throws ``ChiefPhoneProblem``.
@MainActor
public protocol ChiefPhoneService: AnyObject {
    /// `GET /v1/me/chief-phone`.
    func status() async throws -> ChiefPhoneStatus
    /// `POST /v1/me/chief-phone/number`: the account's one number.
    func getNumber(areaCode: String?) async throws -> ChiefPhoneStatus
    /// `DELETE /v1/me/chief-phone/number`: releases it and clears owner, voicemail and recent calls.
    func releaseNumber() async throws
    /// `PUT /v1/me/chief-phone {enabled}`: false pauses calls, true resumes them.
    func setEnabled(_ enabled: Bool) async throws
    /// `POST /v1/me/chief-phone/owner {number}`: starts the check; the owner calls the number and types the code.
    func startOwnerVerification(number: String) async throws -> ChiefPhoneStatus.Verify
    /// `DELETE /v1/me/chief-phone/owner`.
    func removeOwner() async throws
    /// `GET /v1/me/chief-phone/voicemails`.
    func voicemails() async throws -> [ChiefPhoneVoicemail]
}

/// Phone number text: E.164 from what a person types, and E.164 as a person reads it.
public enum ChiefPhoneNumber {
    /// E.164 for a typed number: `+` and 8 to 15 digits as typed, or a 10-digit North American number
    /// (with or without its leading 1). Nil for anything else.
    public static func e164(_ typed: String) -> String? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "0123456789+ ()-.")
        guard !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        let digits = trimmed.filter(\.isNumber)
        if trimmed.hasPrefix("+") {
            guard trimmed.dropFirst().allSatisfy({ $0 != "+" }), (8...15).contains(digits.count), digits.first != "0" else { return nil }
            return "+" + digits
        }
        guard !trimmed.contains("+") else { return nil }
        if digits.count == 10 { return "+1" + digits }
        if digits.count == 11, digits.first == "1" { return "+" + digits }
        return nil
    }

    /// `+14155550142` as `+1 (415) 555-0142`; other countries' numbers stay as the service sent them.
    public static func display(_ e164: String) -> String {
        let digits = e164.filter(\.isNumber)
        guard e164.hasPrefix("+1"), digits.count == 11 else { return e164 }
        let d = Array(digits)
        return "+1 (\(String(d[1...3]))) \(String(d[4...6]))-\(String(d[7...10]))"
    }

    /// The `tel:` link that dials the number.
    public static func telURL(_ e164: String) -> URL? {
        URL(string: "tel:" + e164.filter { $0.isNumber || $0 == "+" })
    }
}

/// Everything the Phone Number page shows, decided from the service's answer alone.
public enum ChiefPhoneScreen: Equatable, Sendable {
    case loading
    /// The first read failed: the problem and Try Again.
    case failed(ChiefPhoneProblem)
    /// No carrier set up: calls aren't set up, nothing else works.
    case notConfigured
    /// No number yet: Get a Number.
    case off
    /// The number is being set up.
    case provisioning
    /// A number: everything else.
    case line(Line)

    public struct Line: Equatable, Sendable {
        /// E.164.
        public var number: String
        public var paused: Bool
        public var owner: OwnerStep
        public var mac: MacLine
        public var voicemailsWaiting: Int
        public var recent: [ChiefPhoneStatus.Call]
    }

    public enum OwnerStep: Equatable, Sendable {
        /// No owner: the field to type one.
        case needsNumber
        /// A code is out: the owner calls the number from `masked` and types it.
        case verifying(code: String, expires: Date?, masked: String?)
        /// The verified owner, masked.
        case verified(masked: String)
    }

    public enum MacLine: Equatable, Sendable {
        /// "Your Mac answers calls".
        case answers
        /// "Mac offline: calls go to voicemail".
        case offline
    }

    /// The page for `status` (nil while the first read runs), the first read's problem, at `now`.
    public static func make(status: ChiefPhoneStatus?, problem: ChiefPhoneProblem?, now: Date = Date()) -> ChiefPhoneScreen {
        guard let status else { return problem.map { .failed($0) } ?? .loading }
        guard status.configured else { return .notConfigured }
        if status.state == .provisioning { return .provisioning }
        guard let number = status.number, !number.isEmpty else { return .off }
        let owner: OwnerStep
        if let current = status.owner, current.verified {
            owner = .verified(masked: current.numberMasked)
        } else if let verify = status.verify, verify.expiresDate.map({ $0 > now }) ?? true {
            owner = .verifying(code: verify.code, expires: verify.expiresDate, masked: status.owner?.numberMasked)
        } else {
            owner = .needsNumber
        }
        return .line(Line(number: number, paused: status.state == .paused, owner: owner,
                          mac: status.mac.online ? .answers : .offline,
                          voicemailsWaiting: max(0, status.voicemail.waiting),
                          recent: status.recent.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }))
    }
}

/// Settings → Chief → Phone Number's state: the last answer, the request in flight and its problem.
@MainActor
@Observable
public final class ChiefPhoneModel {
    public enum Action: Equatable, Sendable {
        case getNumber, verify, pause, resume, release, removeOwner
    }

    public private(set) var status: ChiefPhoneStatus?
    /// The first read's problem (a later failed refresh keeps the last answer on screen).
    public private(set) var loadProblem: ChiefPhoneProblem?
    /// The action running now; the page disables its controls.
    public private(set) var busy: Action?
    /// An action that failed, and why.
    public struct ActionProblem: Equatable, Sendable {
        public var action: Action
        public var problem: ChiefPhoneProblem

        public init(action: Action, problem: ChiefPhoneProblem) {
            self.action = action
            self.problem = problem
        }
    }

    /// The last action's problem, until the person dismisses it.
    public var actionProblem: ActionProblem?
    @ObservationIgnored private let service: any ChiefPhoneService

    public init(service: any ChiefPhoneService) {
        self.service = service
    }

    public var screen: ChiefPhoneScreen { ChiefPhoneScreen.make(status: status, problem: loadProblem) }

    /// Whether Settings shows the Chief row: in developer builds always, elsewhere once the service has a
    /// carrier set up or the account already has a number.
    public func isOffered(developerBuild: Bool) -> Bool {
        Self.offered(status: status, developerBuild: developerBuild)
    }

    public nonisolated static func offered(status: ChiefPhoneStatus?, developerBuild: Bool) -> Bool {
        developerBuild || status?.configured == true || status?.number != nil
    }

    /// Reads the state again. A failure keeps the last answer; with none, the page says why.
    public func load() async {
        do {
            status = try await service.status()
            loadProblem = nil
        } catch is CancellationError {
        } catch {
            if status == nil { loadProblem = Self.problem(error) }
        }
    }

    public func getNumber() async {
        await run(.getNumber) { status = try await service.getNumber(areaCode: nil) }
    }

    /// Starts the owner check for a typed number; an unreadable number fails here without a request.
    public func verifyOwner(typed: String) async {
        guard let number = ChiefPhoneNumber.e164(typed) else {
            actionProblem = ActionProblem(action: .verify, problem: .invalidNumber)
            return
        }
        await run(.verify) {
            let verify = try await service.startOwnerVerification(number: number)
            status?.verify = verify
            try await refresh()
        }
    }

    public func setPaused(_ paused: Bool) async {
        await run(paused ? .pause : .resume) {
            try await service.setEnabled(!paused)
            status?.state = paused ? .paused : .active
            try await refresh()
        }
    }

    public func release() async {
        await run(.release) {
            try await service.releaseNumber()
            try await refresh()
        }
    }

    public func removeOwner() async {
        await run(.removeOwner) {
            try await service.removeOwner()
            status?.owner = nil
            status?.verify = nil
            try await refresh()
        }
    }

    private func refresh() async throws {
        status = try await service.status()
        loadProblem = nil
    }

    private func run(_ action: Action, _ body: () async throws -> Void) async {
        guard busy == nil else { return }
        busy = action
        actionProblem = nil
        defer { busy = nil }
        do {
            try await body()
        } catch is CancellationError {
        } catch {
            actionProblem = ActionProblem(action: action, problem: Self.problem(error))
        }
    }

    private static func problem(_ error: any Error) -> ChiefPhoneProblem {
        if let problem = error as? ChiefPhoneProblem { return problem }
        if let urlError = error as? URLError { return .from(urlError: urlError.code) }
        return .unavailable
    }
}
