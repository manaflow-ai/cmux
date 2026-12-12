public import Foundation
import CmuxNextCompat
import CmuxNextWakeups
import Observation

/// Who drives a phone through cmux: the agent chat or terminal behind an action run (its claim, as
/// `ActionInvocation.callerAgentSession` is).
public struct IPhoneUseAgent: Sendable, Hashable {
    /// The agent's session key (chat session, terminal id), for session approvals.
    public var session: String
    /// The name people see ("Claude Code"); nil: "An agent".
    public var name: String?

    public init(session: String, name: String? = nil) {
        self.session = session
        self.name = name
    }
}

/// One question waiting for the person: may this agent use this phone.
public struct IPhoneUseQuestion: Sendable, Hashable, Identifiable {
    public let id: String
    public let phone: PhoneDeviceID
    public let phoneName: String
    public let agent: IPhoneUseAgent
    /// Whether Always and Never are offered (Approved Phones); Ask Every Time offers this session at most.
    public let remember: Bool
}

/// An agent acting on a phone now, for the tab's banner, its touch ripple and the menu bar.
public struct IPhoneUseActivity: Sendable, Hashable {
    public var agent: IPhoneUseAgent
    public var phoneName: String
    /// When the last agent action on the phone ran.
    public var lastAction: Date
    /// The last point an agent touched, in device points (the ripple).
    public var lastTouch: PhonePoint?
    /// Bumped on every agent touch, so a view draws one ripple per touch.
    public var touchCount: Int
}

/// iPhone Use's state in the app: the setting, saved approvals (a file, like Computer Use's), this run's session
/// approvals, questions waiting for the person, phones the person stopped, and which agent acts on which phone.
/// Every agent phone action passes ``authorize(_:phone:agent:access:)`` first; the decision is
/// ``IPhoneUseRules`` (`cmux-phone-core`).
@MainActor @Observable
public final class IPhoneUseSession {
    /// The setting `iphoneUse.mode`; the app reads it from settings.
    @ObservationIgnored public var mode: @MainActor () -> IPhoneUseMode = { .default }
    public private(set) var saved: IPhoneUseSavedApprovals
    /// Phone ids each agent session approved for itself (Allow for This Session).
    private var sessionApprovals: [String: Set<String>] = [:]
    /// Questions waiting, oldest first.
    public private(set) var questions: [IPhoneUseQuestion] = []
    /// Phones the person stopped; agent actions on them are refused until allowed again.
    public private(set) var stopped: Set<PhoneDeviceID> = []
    /// Agents acting on phones now (a phone falls out ``idleAfter`` after its last agent action).
    public private(set) var activity: [PhoneDeviceID: IPhoneUseActivity] = [:]
    /// Shows a new question (the app's approval panel); its answer comes back through ``answer(_:_:)``.
    @ObservationIgnored public var present: (@MainActor (IPhoneUseQuestion) -> Void)?
    /// Takes a question off screen once it is answered (from anywhere: the card, `phone.approve`, Stop).
    @ObservationIgnored public var withdraw: (@MainActor (String) -> Void)?
    @ObservationIgnored private var waiting: [String: CheckedContinuation<IPhoneUseAnswer, Never>] = [:]
    @ObservationIgnored private let file: URL?
    @ObservationIgnored private var nextID = 0
    /// How long a phone shows as driven after the last agent action.
    @ObservationIgnored public var idleAfter: Duration = .seconds(8)
    @ObservationIgnored private var expiry: [PhoneDeviceID: DemandTimer] = [:]
    /// How long a question waits for the person before it counts as Deny: under the `ip_*` tools' 210 s wait, so
    /// the agent hears `approval_denied` rather than a timeout.
    @ObservationIgnored public var questionTimeout: Duration = .seconds(200)
    @ObservationIgnored private var questionTimers: [String: DemandTimer] = [:]

    /// - Parameter file: where saved approvals persist (nil: memory only, tests); ``loadSaved()`` reads it.
    public init(file: URL?) {
        self.file = file
        saved = IPhoneUseSavedApprovals()
    }

    /// Reads the saved approvals from the file, off the main thread (the app calls it once at launch).
    public func loadSaved() async {
        guard let file, let read = await Self.read(file) else { return }
        saved = read
    }

    @concurrent nonisolated static func read(_ file: URL) async -> IPhoneUseSavedApprovals? {
        (try? Data(blockingContentsOf: file)).flatMap { try? JSONDecoder().decode(IPhoneUseSavedApprovals.self, from: $0) }
    }

    @concurrent nonisolated static func write(_ approvals: IPhoneUseSavedApprovals, to file: URL) async {
        try? FileManager.checked.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try? encoder.encode(approvals).blockingWrite(to: file, options: .atomic)
    }

    /// Lets `agent` look at or act on `phone`, asking the person when the rules say so. Throws the refusal.
    public func authorize(_ phone: PhoneDeviceID, phoneName: String, agent: IPhoneUseAgent, access: IPhoneUseAccess) async throws {
        if access == .act, isStopped(phone) { throw PhoneError.stoppedByPerson }
        let approvals = sessionApprovals[agent.session] ?? []
        switch IPhoneUseRules.decide(mode: mode(), phone: phone, access: access, saved: saved, session: approvals) {
        case .allow: return
        case .deny(let code, let message): throw PhoneError.iPhoneUseDenied(code: code, message: message)
        case .ask(let remember):
            nextID += 1
            let question = IPhoneUseQuestion(id: "iphone-\(nextID)", phone: phone, phoneName: phoneName, agent: agent, remember: remember)
            let answer = await withCheckedContinuation { (continuation: CheckedContinuation<IPhoneUseAnswer, Never>) in
                waiting[question.id] = continuation
                questions.append(question)
                present?(question)
                let timer = DemandTimer(owner: "phone.iphone-use.question")
                questionTimers[question.id] = timer
                timer.schedule(after: questionTimeout) { @MainActor [weak self] in self?.answer(question.id, .deny) }
            }
            let result = IPhoneUseRules.apply(answer, phone: phone, remember: remember, saved: saved)
            if result.session { sessionApprovals[agent.session, default: []].insert(phone.description) }
            if result.saved != saved { save(result.saved) }
            guard result.allowed else { throw PhoneError.iPhoneUseRefused }
            if access == .act, isStopped(phone) { throw PhoneError.stoppedByPerson }
        }
    }

    /// The phone ids `agent` approved for its session.
    public func sessionApprovals(of agent: IPhoneUseAgent) -> Set<String> { sessionApprovals[agent.session] ?? [] }

    /// Answers the question `id`; false when no such question waits (answered, or never asked).
    @discardableResult
    public func answer(_ id: String, _ answer: IPhoneUseAnswer) -> Bool {
        guard let continuation = waiting.removeValue(forKey: id) else { return false }
        questionTimers.removeValue(forKey: id)?.cancel()
        questions.removeAll { $0.id == id }
        withdraw?(id)
        continuation.resume(returning: answer)
        return true
    }

    /// Stop: agents take no further action on `phone` (nil: every phone) until ``resume(_:)``; open questions for it
    /// are denied.
    public func stop(_ phone: PhoneDeviceID?) {
        let phones = phone.map { [$0] } ?? Array(Set(activity.keys).union(questions.map(\.phone)))
        stopped.formUnion(phones)
        if phone == nil { stoppedEverywhere = true }
        for question in questions where phone == nil || question.phone == phone { answer(question.id, .deny) }
        for id in phones { endActivity(id) }
    }

    /// Stop on every phone, including ones no agent has touched yet.
    public private(set) var stoppedEverywhere = false

    /// Agents may act on `phone` again (the tab's Allow Again).
    public func resume(_ phone: PhoneDeviceID) {
        if stopped.contains(phone) { stopped.remove(phone) }
        if stoppedEverywhere { stoppedEverywhere = false }
    }

    /// Whether agent actions on `phone` are refused now.
    public func isStopped(_ phone: PhoneDeviceID) -> Bool { stopped.contains(phone) || stoppedEverywhere }

    /// An agent action on `phone` ran (touch: where it touched).
    public func noteAction(_ phone: PhoneDeviceID, phoneName: String, agent: IPhoneUseAgent, touch: PhonePoint?) {
        var entry = activity[phone] ?? IPhoneUseActivity(agent: agent, phoneName: phoneName, lastAction: Date(), lastTouch: nil, touchCount: 0)
        entry.agent = agent
        entry.lastAction = Date()
        if let touch {
            entry.lastTouch = touch
            entry.touchCount += 1
        }
        activity[phone] = entry
        let timer = expiry[phone] ?? DemandTimer(owner: "phone.iphone-use.activity")
        expiry[phone] = timer
        // The banner lingers a moment after the agent's last action, then the phone shows as free again.
        timer.schedule(after: idleAfter) { @MainActor [weak self] in self?.endActivity(phone) }
    }

    private func endActivity(_ phone: PhoneDeviceID) {
        expiry.removeValue(forKey: phone)?.cancel()
        if activity[phone] != nil { activity[phone] = nil }
    }

    /// Forgets the saved answer for `phone` (Settings' Forget).
    public func forget(_ phone: String) {
        let next = IPhoneUseRules.forget(phone, saved: saved)
        if next != saved { save(next) }
    }

    /// Saves Always (`allowed`) or Never for `phone`.
    public func setSaved(_ phone: String, allowed: Bool) {
        var next = saved
        next.set(phone, always: allowed)
        save(next)
    }

    private func save(_ next: IPhoneUseSavedApprovals) {
        saved = next
        guard let file else { return }
        // Writes go in order: each waits for the one before, off the main thread.
        let previous = writing
        // task-owner: the session; each write finishes the file the person's last answer describes.
        writing = Task { @MainActor in
            await previous?.value
            await Self.write(next, to: file)
        }
    }

    /// The last write of the saved approvals (tests wait for it).
    @ObservationIgnored public private(set) var writing: Task<Void, Never>?
}
