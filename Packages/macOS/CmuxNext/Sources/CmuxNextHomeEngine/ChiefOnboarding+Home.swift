public import CmuxHomeCore
public import CmuxNextActions
public import CmuxNextHome
public import CmuxNextHomeModel
import CmuxNextCompat

extension ChiefOnboarding {
    /// Settings > Chief, where the model picker's "More Settings…" goes.
    public static let chiefSettingsRoute = "#/settings/chief"
    /// Settings > Agents, where each harness has its sign-in and its install.
    public static let agentsSettingsRoute = "#/settings/agents"

    /// Meet Chief greeted the person in this launch: its greeting stands where the welcome stood, so the welcome
    /// counts as shown in `conversation` and never plays after it. False when Meet Chief did not start (the
    /// welcome plays).
    public func standsForWelcome(_ intro: ChiefIntroStore, in transcript: HomeNativeTranscriptView?, conversation: ConversationID) -> Bool {
        guard startedThisLaunch else { return false }
        intro.markShown(.welcome, for: conversation)
        transcript?.welcomesInChat = false
        return true
    }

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
    ///   - openSettings: Opens Settings at a route: ``chiefSettingsRoute`` (the model picker's "More Settings…"),
    ///     or ``agentsSettingsRoute`` (a harness's sign-in or install: each harness has both there).
    /// - Returns: The watch; the caller cancels it with its view.
    public func follow(in transcript: HomeNativeTranscriptView, conversation id: ConversationID, store: HomeStore,
                       archivedChiefs: @escaping @MainActor @Sendable () -> Set<String>,
                       registry: ActionRegistry, chief: HomeChiefOnboardingChief? = nil,
                       openSettings: @escaping @MainActor (String) -> Void = { _ in }) -> Task<Void, Never> {
        transcript.onChiefOnboarding = { [weak self, weak transcript] action in
            guard let self else { return }
            switch action {
            case .next, .skip: finish()
            case .back: back()
            // A DEV preview changes nothing real: its permission mode is kept on `chief` and never written.
            case .choose(let mode):
                if let chief, chief.setup.simulated { chief.previewMode = mode } else { choose(mode) }
            case .autoRoute(let on): if chief?.setup.simulated != true { chooseAutoRoute(on) }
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
            case .connect: openSettings(Self.agentsSettingsRoute)
            case .recheck: _ = chief?.refresh(fresh: true)
            case .simulate(let simulation): chief?.simulate(simulation)
            case .moreSettings: openSettings(Self.chiefSettingsRoute)
            }
        }
        // The startup check's default is written only while Meet Chief introduces this Chief (below): a Chief the
        // person already uses keeps the engine it has.
        chief?.writesDefault = false
        chief?.refresh()
        // task-owner: lives until the caller cancels it with its view; event-driven (Observation of this model, the
        // settings it reads, the Chief's engine and the store).
        return Task { [weak self, weak transcript] in
            var shownAt: UInt64?  // the chat's newest message when Meet Chief first showed here
            // The Chief chat as Meet Chief reads it (nil: not a Chief chat): its newest message, the other Chiefs, the
            // state while it shows (read here, so a change runs the loop) and whether it was reopened.
            for await seen in ObservationStream({ [weak self] () -> (lastSeq: UInt64, others: Int, state: HomeChiefOnboardingState?,
                                                                      picker: HomeChiefOnboardingState?, reopened: Bool)? in
                guard let self, let summary = store.rows.first(where: { $0.summary.id == id })?.summary,
                      summary.participants.contains(where: { $0.agentClass == .chief }) else { return nil }
                let others = HomeArchivedChiefs(archivedChiefs(), me: store.me?.id).otherChiefs(than: id, in: store.rows)
                var state = shows ? HomeChiefOnboardingState(self) : nil
                if let mode = chief?.previewMode { state?.mode = mode }
                state?.engine = chief?.engine
                state?.setup = chief?.setup ?? HomeChiefOnboardingSetup(phase: .ready)
                state?.held = chief?.held
                state?.renameFailed = chief?.renameFailed ?? false
                state?.chiefName = summary.participants.first(where: { $0.agentClass == .chief })?.displayName ?? ""
                // The model picker under the header's name pill shows the same engine, check and mode whether or
                // not Meet Chief shows; a Chief with no engine here has none.
                let picker = chief.map { self.pickerState(engine: $0.engine, setup: $0.setup, previewMode: $0.previewMode) }
                return (summary.lastSeq, others, state, picker, reopened)
            }) {
                guard let self, let transcript else { return }
                let spot = seen.map { self.place(chatAt: $0.lastSeq, shownAt: shownAt, otherChiefs: $0.others) } ?? .hidden
                if spot == .ends { finish() }
                shownAt = spot == .shows ? shownAt ?? seen?.lastSeq : nil
                // Meet Chief opened again from the palette is over a Chief the person already uses: no default then.
                chief?.writesDefault = spot == .shows && seen?.reopened != true
                // A DEV preview belongs to Meet Chief: once it is off screen the picker shows this Mac's own again.
                if spot != .shows, chief?.setup.simulated == true { chief?.simulate(.live) }
                transcript.showChiefOnboarding(spot == .shows ? seen?.state : nil)
                transcript.showChiefPicker(seen?.picker)
            }
        }
    }

    /// What the Chief's model picker shows (the panel under the header's name pill): the engine, the startup
    /// check's answer and the permission mode. It does not depend on Meet Chief showing: the picker opens on a
    /// Chief chat long after Meet Chief ended (`HomeChiefOnboardingState(self)` is nil then).
    /// - Parameters:
    ///   - engine: The Chief's engine, nil until it answers.
    ///   - setup: The startup check's answer.
    ///   - previewMode: The mode picked inside a DEV preview, shown in place of the saved one.
    func pickerState(engine: HomeChiefOnboardingEngine?, setup: HomeChiefOnboardingSetup,
                     previewMode: ChiefPermissionMode? = nil) -> HomeChiefOnboardingState {
        var state = HomeChiefOnboardingState(step: step, index: 0, count: 1, mode: previewMode ?? mode, canChooseMode: canChooseMode,
                                             modeManaged: modeManaged, autoRoute: autoRoute, writeFailed: writeFailed, engine: engine)
        state.setup = setup
        return state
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
