public import CmuxHomeCore
public import CmuxNextActions
public import CmuxNextHome
public import CmuxNextHomeModel
import CmuxNextCompat

extension ChiefOnboarding {
    /// Shows Meet Chief on `transcript` where ``place(chatAt:shownAt:otherChiefs:)`` says (the first run on the
    /// person's only, empty Chief chat; from the palette on any Chief chat), runs its clicks on this model and on
    /// `chief`, and ends it for good when a message arrives while it shows (the person started chatting). Every Home
    /// view follows this one model, so each window shows the same thing.
    ///
    /// A message the person sends while it shows goes through `chief` (``HomeChiefOnboardingChief/send(_:deliver:)``):
    /// Chief's greeting is stored as the chat's first messages, then the message is sent after it, so the chat
    /// keeps what Chief said.
    /// - Parameters:
    ///   - transcript: The Chief chat's transcript.
    ///   - id: The Chief chat.
    ///   - store: Home's conversations.
    ///   - archivedChiefs: The archived and deleted Chiefs' agent ids (``HomeArchivedChiefs``), read on each change.
    ///   - registry: The app's actions.
    ///   - chief: The Chief it introduces (its engine, the startup check, its name); nil shows the settings only.
    ///   - connect: Opens the sign-in or install of a harness (its acpmux id).
    /// - Returns: The watch; the caller cancels it with its view.
    public func follow(in transcript: HomeNativeTranscriptView, conversation id: ConversationID, store: HomeStore,
                       archivedChiefs: @escaping @MainActor @Sendable () -> Set<String>,
                       registry: ActionRegistry, chief: HomeChiefOnboardingChief? = nil,
                       connect: @escaping @MainActor (String) -> Void = { _ in }) -> Task<Void, Never> {
        transcript.onChiefOnboarding = { [weak self, weak transcript] action in
            guard let self else { return }
            switch action {
            case .next, .skip: finish()
            case .back: back()
            case .choose(let mode): choose(mode)
            case .autoRoute(let on): chooseAutoRoute(on)
            case .harness(let id): chief?.pickHarness(id)
            case .model(let value): chief?.pickModel(value)
            case .engine(let harness, let model): chief?.pick(harness: harness, model: model)
            case .effort(let value): chief?.pickEffort(value)
            case .rename(let name): chief?.rename(to: name)
            // The Chief's settings card, where its photo changes (the header's name pill opens it too).
            case .editPhoto: transcript?.onNamePill()
            case .send(let text):
                guard let chief else {
                    transcript?.sendChiefOnboardingHeld(text)
                    return
                }
                chief.send(text) { [weak transcript] held in transcript?.sendChiefOnboardingHeld(held) }
            case .connect(let harness): connect(harness)
            case .recheck: _ = chief?.refresh()
            case .simulate(let simulation): chief?.simulate(simulation)
            }
        }
        chief?.refresh()
        // task-owner: lives until the caller cancels it with its view; event-driven (Observation of this model, the
        // settings it reads, the Chief's engine and the store).
        return Task { [weak self, weak transcript] in
            var shownAt: UInt64?  // the chat's newest message when Meet Chief first showed here
            // The Chief chat as Meet Chief reads it (nil: not a Chief chat): its newest message, the other Chiefs, the
            // state while it shows (read here, so a change runs the loop) and whether it was reopened.
            for await seen in ObservationStream({ [weak self] () -> (lastSeq: UInt64, others: Int, state: HomeChiefOnboardingState?, reopened: Bool)? in
                guard let self, let summary = store.rows.first(where: { $0.summary.id == id })?.summary,
                      summary.participants.contains(where: { $0.agentClass == .chief }) else { return nil }
                let others = HomeArchivedChiefs(archivedChiefs(), me: store.me?.id).otherChiefs(than: id, in: store.rows)
                var state = shows ? HomeChiefOnboardingState(self) : nil
                state?.engine = chief?.engine
                state?.setup = chief?.setup ?? HomeChiefOnboardingSetup(phase: .ready)
                state?.held = chief?.held
                state?.renameFailed = chief?.renameFailed ?? false
                state?.chiefName = summary.participants.first(where: { $0.agentClass == .chief })?.displayName ?? ""
                return (summary.lastSeq, others, state, reopened)
            }) {
                guard let self, let transcript else { return }
                let spot = seen.map { self.place(chatAt: $0.lastSeq, shownAt: shownAt, otherChiefs: $0.others) } ?? .hidden
                if spot == .ends { finish() }
                shownAt = spot == .shows ? shownAt ?? seen?.lastSeq : nil
                transcript.showChiefOnboarding(spot == .shows ? seen?.state : nil)
            }
        }
    }

    /// Meet Chief in the palette (`home.meetChief`): shows the card again from its first step and brings the Chief
    /// chat forward (`home.show`, then `home.openChief`), also when the chat has messages.
    /// - Parameter registry: The app's actions.
    public func bindMeetChief(into registry: ActionRegistry) {
        registry.bindEffect("home.meetChief") { [weak self, weak registry] invocation in
            self?.reopen()
            _ = registry?.perform("home.show", invocation: invocation)
            _ = registry?.perform("home.openChief", invocation: invocation)
            return .done
        }
    }

    /// Debug and capture tours (`debug.onboarding`): `meet_chief` shows Meet Chief again (`step` is read past: there
    /// is one), `meet_chief_next` and `meet_chief_end` end it, `meet_chief_back` does nothing, and any other
    /// `meet_chief*` action only reads it.
    /// - Returns: The state after the action, as text.
    public func debugRun(_ action: String, step: String?) -> [String: String] {
        switch action {
        case "meet_chief": reopen(step: step)
        case "meet_chief_next": next()
        case "meet_chief_back": back()
        case "meet_chief_end": finish()
        default: break
        }
        return ["shows": "\(shows)", "decided": "\(decided)", "step": self.step.rawValue, "mode": mode.rawValue,
                "auto_route": "\(autoRoute)", "write_failed": "\(writeFailed)"]
    }
}
