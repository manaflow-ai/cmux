public import CmuxHomeCore
public import CmuxNextActions
public import CmuxNextHome
public import CmuxNextHomeModel
import CmuxNextCompat

extension ChiefOnboarding {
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
    ///   - chief: The Chief Meet Chief sets up (its engine, its name); nil shows the mode only.
    ///   - greet: Stores Chief's opening lines as its real messages (``ChiefWelcomePlayer/importGreeting(_:in:source:connection:)``)
    ///     before the person's first message goes; nil stores nothing (a cloud Chief).
    /// - Returns: The watch; the caller cancels it with its view.
    public func follow(in transcript: HomeNativeTranscriptView, conversation id: ConversationID, store: HomeStore,
                       archivedChiefs: @escaping @MainActor @Sendable () -> Set<String>,
                       registry: ActionRegistry, chief: HomeChiefOnboardingChief? = nil,
                       greet: (@MainActor ([String]) async -> Void)? = nil) -> Task<Void, Never> {
        // A message for Chief while the card shows. On the first run it waits for the startup check (the card shows
        // it as sent), then Chief's opening lines are stored as its messages and the message goes after them: the
        // conversation keeps the greeting, and the first message ends Meet Chief. Reopened (the chat has history),
        // it goes at once.
        // Every message sent while the check runs waits, in order: none is dropped.
        let held = HeldChiefMessages()
        let send: (String) -> Bool = { [weak self, weak transcript] text in
            guard let self, let transcript, !reopened else { return false }
            held.texts.append(text)
            transcript.showChiefOnboardingHeld(held.texts.joined(separator: "\n\n"))
            guard held.texts.count == 1 else { return true }
            // task-owner: the held messages; the check they wait on is bounded (HomeChiefOnboardingChief.checkTimeout)
            Task { @MainActor [weak transcript] in
                await chief?.untilResolved()
                guard let transcript else { return }
                await greet?(transcript.chiefOnboardingLines(chief?.engine))
                let texts = held.texts
                held.texts = []
                transcript.showChiefOnboardingHeld(nil)
                transcript.sendChiefOnboardingMessages(texts)
            }
            return true
        }
        transcript.onChiefOnboardingSend = send
        transcript.onChiefOnboarding = { [weak self, weak transcript] action in
            guard let self else { return }
            switch action {
            case .next: next()
            case .back: back()
            case .skip: finish()
            // A DEV simulation shows the mode it picks and writes nothing.
            case .choose(let mode): if chief?.isSimulating == true { chief?.simulateMode(mode) } else { choose(mode) }
            case .autoRoute(let on): chooseAutoRoute(on)
            case .harness(let id): chief?.pickHarness(id)
            case .model(let value): chief?.pickModel(value)
            case .effort(let value): chief?.pickEffort(value)
            case .rename(let name): chief?.rename(to: name)
            // The Chief's settings card, where its photo changes (the header's name pill opens it too).
            case .editPhoto: transcript?.onNamePill()
            case .starter(let prompt): if !send(prompt) { transcript?.sendChiefOnboardingMessages([prompt]) }
            case .signIn(let id): chief?.signIn(id)
            case .install(let id): chief?.install(id)
            case .simulate(let simulation): chief?.simulate(simulation)
            case .pickerOpened: chief?.refresh()
            // The transcript sends More Settings… to its host; nothing to do here.
            case .moreSettings: break
            }
        }
        // The startup check reads what this Mac has signed in (the picker shows it on every Chief chat). Only when the
        // first run's Meet Chief shows may it switch Chief to the best signed-in harness (below; once per install), so
        // an existing Chief's engine is never changed for the person.
        chief?.check(autoApply: false)
        // task-owner: lives until the caller cancels it with its view; event-driven (Observation of this model, the
        // settings it reads and the store).
        return Task { [weak self, weak transcript] in
            var shownAt: UInt64?  // the chat's newest message when the card first showed here
            // The Chief chat as the card reads it (nil: not a Chief chat): its newest message, the other Chiefs, the
            // card's state while it shows (read here, so a step's change runs the loop) and whether it was reopened.
            for await seen in ObservationStream({ [weak self] () -> (lastSeq: UInt64, others: Int, state: HomeChiefOnboardingState?, reopened: Bool,
                                                                        picker: HomeChiefOnboardingState?)? in
                guard let self, let summary = store.rows.first(where: { $0.summary.id == id })?.summary,
                      summary.participants.contains(where: { $0.agentClass == .chief }) else { return nil }
                let others = HomeArchivedChiefs(archivedChiefs(), me: store.me?.id).otherChiefs(than: id, in: store.rows)
                var state = shows ? HomeChiefOnboardingState(self) : nil
                state?.engine = chief?.engine
                if let mode = chief?.simulatedMode { state?.mode = mode }
                state?.renameFailed = chief?.renameFailed ?? false
                state?.chiefName = summary.participants.first(where: { $0.agentClass == .chief })?.displayName ?? ""
                // The model picker under "Chief >" shows on every Chief chat, Meet Chief or not.
                var picker = HomeChiefOnboardingState(step: .meet, index: 0, count: 1, mode: chief?.simulatedMode ?? mode,
                                                      canChooseMode: canChooseMode, modeManaged: modeManaged, autoRoute: autoRoute,
                                                      writeFailed: writeFailed, engine: chief?.engine)
                picker.chiefName = state?.chiefName ?? ""
                return (summary.lastSeq, others, state, reopened, picker)
            }) {
                transcript?.chiefPicker.setState(seen?.picker)
                guard let self, let transcript else { return }
                let spot = seen.map { self.place(chatAt: $0.lastSeq, shownAt: shownAt, otherChiefs: $0.others) } ?? .hidden
                if spot == .ends { finish() }
                // The card shows here for the first time: on the first run (not reopened), the check may apply its default.
                if spot == .shows, shownAt == nil, seen?.reopened == false { chief?.check(autoApply: true) }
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

/// Meet Chief's messages waiting for the startup check, oldest first.
@MainActor
private final class HeldChiefMessages {
    var texts: [String] = []
}
