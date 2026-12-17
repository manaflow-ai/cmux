public import CmuxHomeCore
public import CmuxNextActions
public import CmuxNextHome
public import CmuxNextHomeModel
import CmuxNextCompat

extension ChiefOnboarding {
    /// Whether a launch's Home stops waiting on Meet Chief (``HomeLaunchWait/chief``): the launch decided whether it
    /// shows, and the chat is listed with its participants, so the card is placed or known not to show. An unlisted
    /// chat may still turn out to be the empty Chief chat; the launch's reveal deadline bounds that wait.
    /// - Parameters:
    ///   - decided: Whether this launch decided if Meet Chief shows (``decided``).
    ///   - chatListed: Whether Home's store lists the chat with its participants.
    nonisolated static func launchSettles(decided: Bool, chatListed: Bool) -> Bool { decided && chatListed }

    /// Shows Meet Chief on `transcript` where ``place(chatAt:shownAt:otherChiefs:)`` says (the first run on the
    /// person's only, empty Chief chat; from the palette on any Chief chat), runs the card's clicks on this model, and
    /// ends it for good when a message arrives while it shows (the person started chatting). Every Home view follows
    /// this one model, so each window shows the same step.
    /// - Parameters:
    ///   - transcript: The Chief chat's transcript.
    ///   - id: The Chief chat.
    ///   - store: Home's conversations.
    ///   - archivedChiefs: The archived and deleted Chiefs' agent ids (``HomeArchivedChiefs``), read on each change.
    ///   - registry: The app's actions.
    ///   - chief: The Chief the harness and customize steps set up (its engine, its name); nil shows those steps'
    ///     settings only.
    /// - Returns: The watch; the caller cancels it with its view.
    public func follow(in transcript: HomeNativeTranscriptView, conversation id: ConversationID, store: HomeStore,
                       archivedChiefs: @escaping @MainActor @Sendable () -> Set<String>,
                       registry: ActionRegistry, chief: HomeChiefOnboardingChief? = nil) -> Task<Void, Never> {
        transcript.onChiefOnboarding = { [weak self, weak transcript] action in
            guard let self else { return }
            switch action {
            case .next: next()
            case .back: back()
            case .skip:
                chief?.cancelSetup()
                finish()
            case .choose(let mode): choose(mode)
            case .autoRoute(let on): chooseAutoRoute(on)
            case .harness(let id): chief?.pickHarness(id)
            case .model(let value): chief?.pickModel(value)
            case .effort(let value): chief?.pickEffort(value)
            case .rename(let name): chief?.rename(to: name)
            // The Chief's settings card, where its photo changes (the header's name pill opens it too).
            case .editPhoto: transcript?.onNamePill()
            case .install(let id): chief?.install(id)
            case .way(let id, let way): chief?.pickWay(id, way)
            case .signIn(let id): chief?.signIn(id)
            case .saveKey(let id, let key): chief?.saveKey(id, key)
            case .submitCode(let id, let code): chief?.submitCode(id, code)
            case .cancelSetup: chief?.cancelSetup()
            }
        }
        chief?.refresh()
        // task-owner: lives until the caller cancels it with its view; event-driven (Observation of this model, the
        // settings it reads and the store).
        return Task { [weak self, weak transcript] in
            var shownAt: UInt64?  // the chat's newest message when the card first showed here
            var onHarness = false  // the harness step shows: its setups are read each time it comes up
            // The Chief chat as the card reads it (nil: not a Chief chat): its newest message, the other Chiefs, the
            // card's state while it shows (read here, so a step's change runs the loop) and whether it was reopened.
            for await seen in ObservationStream({ [weak self] () -> (lastSeq: UInt64, others: Int, state: HomeChiefOnboardingState?, reopened: Bool)? in
                _ = self?.decided  // read: the launch's decision runs the loop, which then settles the card for the host
                guard let self, let summary = store.rows.first(where: { $0.summary.id == id })?.summary,
                      summary.participants.contains(where: { $0.agentClass == .chief }) else { return nil }
                let others = HomeArchivedChiefs(archivedChiefs(), me: store.me?.id).otherChiefs(than: id, in: store.rows)
                var state = shows ? HomeChiefOnboardingState(self) : nil
                state?.engine = chief?.engine
                state?.renameFailed = chief?.renameFailed ?? false
                state?.chiefName = summary.participants.first(where: { $0.agentClass == .chief })?.displayName ?? ""
                return (summary.lastSeq, others, state, reopened)
            }) {
                guard let self, let transcript else { return }
                let spot = seen.map { self.place(chatAt: $0.lastSeq, shownAt: shownAt, otherChiefs: $0.others) } ?? .hidden
                if spot == .ends { finish() }
                shownAt = spot == .shows ? shownAt ?? seen?.lastSeq : nil
                transcript.showChiefOnboarding(spot == .shows ? seen?.state : nil)
                // A chat not listed yet (its row or participants still loading) may be the empty Chief chat whose card is
                // still to come: the launch keeps Home held for it, so the reveal never shows an empty pane (RFD 0082).
                let listed = store.rows.contains { $0.summary.id == id && !$0.summary.participants.isEmpty }
                if Self.launchSettles(decided: decided, chatListed: listed) { transcript.launchHold.arrived(.chief) }
                // The daemon may not have answered when the chat opened (app launch): read again as the step shows.
                let harnessShows = spot == .shows && seen?.state?.step == .harness
                if harnessShows, !onHarness { chief?.readSetups() }
                onHarness = harnessShows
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

    /// Debug and capture tours (`debug.onboarding`): `meet_chief` shows Meet Chief again at `step` (meet, access for
    /// the harness step, look for the customize step; default meet), `meet_chief_next`, `meet_chief_back` and `meet_chief_end` act as its buttons do, and any
    /// other `meet_chief*` action only reads it.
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
