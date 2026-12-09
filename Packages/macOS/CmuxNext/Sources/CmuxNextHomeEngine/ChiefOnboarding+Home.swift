public import CmuxHomeCore
public import CmuxNextActions
public import CmuxNextHome
public import CmuxNextHomeModel
import CmuxNextCompat

extension ChiefOnboarding {
    /// Connects Meet Chief to `transcript` for conversation `id`:
    /// - Runs the safe startup probe & auto-pick immediately (zero human gate).
    /// - Never intercepts prompts once auto-pick resolves; if a prompt arrives while the tiny startup probe
    ///   is still running, visibly holds it ("Finishing model check…") and auto-sends it on the auto-picked
    ///   harness the instant the probe resolves.
    /// - Never vanishes Chief's intro or Liquid Glass pill on send: marks onboarding completed for future
    ///   launches and suppresses legacy "Welcome to cmux!" replay while keeping the session intro in place.
    public func follow(in transcript: HomeNativeTranscriptView, conversation id: ConversationID, store: HomeStore,
                       archivedChiefs: @escaping @MainActor @Sendable () -> Set<String>,
                       registry: ActionRegistry, chief: HomeChiefOnboardingChief? = nil,
                       accountInfo: @escaping @MainActor () -> (initial: String, label: String) = { ("U", "Local account") },
                       isDevBuild: Bool = false,
                       onSignIn: @escaping @MainActor (String) -> Void = { _ in },
                       onOpenMoreSettings: @escaping @MainActor () -> Void = {},
                       onSettled: @escaping @MainActor () -> Void = {}) -> Task<Void, Never> {
        var queuedPrompt: String?
        var sessionShown = false

        let pushQueue: @MainActor (String?) -> Void = { [weak transcript] text in
            queuedPrompt = text
            transcript?.setChiefOnboardingQueuedPrompt(text)
        }

        let flushQueuedPrompt: @MainActor () -> Void = { [weak transcript, weak chief] in
            guard let prompt = queuedPrompt else { return }
            pushQueue(nil)
            // Never dispatch real messages while previewing a simulated DEV scenario.
            guard chief?.simulation == .live else { return }
            transcript?.submitQueuedChiefPrompt(prompt)
        }

        chief?.onSignIn = onSignIn
        chief?.onReadyForChat = { [weak self] in
            onSettled()
            self?.markSetupComplete()
            flushQueuedPrompt()
        }

        transcript.onChiefOnboardingQueuePrompt = { [weak chief] text in
            guard let chief else { return false }
            let isChecking = chief.engine?.isChecking ?? true
            guard isChecking else { return false }
            pushQueue(text)
            return true
        }

        transcript.onChiefOnboarding = { [weak self, weak chief] action in
            guard let self else { return }
            switch action {
            case .select(let harness, let model, let effort):
                chief?.select(harness: harness, model: model, effort: effort)
            case .harness(let harnessID):
                chief?.pickHarness(harnessID)
            case .model(let value):
                chief?.pickModel(value)
            case .effort(let value):
                chief?.pickEffort(value)
            case .signIn(let harnessID):
                onSignIn(harnessID)
            case .openMoreSettings:
                onOpenMoreSettings()
            case .simulate(let scenario):
                chief?.setSimulation(scenario)
                if scenario != .checking {
                    pushQueue(nil)
                }
            case .dismiss:
                pushQueue(nil)
                sessionShown = false
                finish()
            }
        }

        chief?.refresh()

        // task-owner: lives until the caller cancels it with its view; event-driven (Observation of this model,
        // the Chief auto-pick controller, and the store).
        return Task { [weak self, weak transcript] in
            var shownAt: UInt64?
            for await seen in ObservationStream({ [weak self] () -> (lastSeq: UInt64, others: Int, state: HomeChiefOnboardingState?, engine: HomeChiefOnboardingEngine?, simulation: HomeChiefOnboardingEngine.SimulationScenario, reopened: Bool)? in
                guard let self, let summary = store.rows.first(where: { $0.summary.id == id })?.summary,
                      summary.participants.contains(where: { $0.agentClass == .chief }) else { return nil }
                let others = HomeArchivedChiefs(archivedChiefs(), me: store.me?.id).otherChiefs(than: id, in: store.rows)
                let account = accountInfo()
                let engine = chief?.engine
                let simulation = chief?.simulation ?? .live
                var state = shows ? HomeChiefOnboardingState(self, accountInitial: account.initial, accountLabel: account.label, isDevBuild: isDevBuild) : nil
                state?.engine = engine
                state?.simulation = simulation
                state?.queuedPrompt = queuedPrompt
                return (summary.lastSeq, others, state, engine, simulation, reopened)
            }) {
                guard let self, let transcript else { return }
                let spot = seen.map { self.place(chatAt: $0.lastSeq, shownAt: shownAt, otherChiefs: $0.others) } ?? .hidden
                switch spot {
                case .shows:
                    sessionShown = true
                    shownAt = shownAt ?? seen?.lastSeq
                    var nextState = seen?.state
                    nextState?.queuedPrompt = queuedPrompt
                    transcript.showChiefOnboarding(nextState)
                case .ends:
                    // The person sent their first message! Persist completion for future launches and
                    // suppress legacy "Welcome to cmux!" replay, but NEVER vanish Chief's intro + pill mid-session.
                    markSetupComplete()
                    onSettled()
                    if sessionShown, var nextState = seen?.state {
                        nextState.queuedPrompt = queuedPrompt
                        transcript.showChiefOnboarding(nextState)
                    } else {
                        finish()
                        transcript.showChiefOnboarding(nil)
                        if let engine = seen?.engine {
                            let account = accountInfo()
                            transcript.updateChiefModelPickerState(HomeChiefOnboardingState(
                                engine: engine,
                                accountInitial: account.initial,
                                accountLabel: account.label,
                                isDevBuild: isDevBuild,
                                simulation: seen?.simulation ?? .live
                            ))
                        }
                    }
                case .hidden:
                    sessionShown = false
                    shownAt = nil
                    transcript.showChiefOnboarding(nil)
                    // Keep the shared `Chief >` floating model picker fed with live engine state forever.
                    if let engine = seen?.engine {
                        let account = accountInfo()
                        let pickerState = HomeChiefOnboardingState(
                            engine: engine,
                            accountInitial: account.initial,
                            accountLabel: account.label,
                            isDevBuild: isDevBuild,
                            simulation: seen?.simulation ?? .live
                        )
                        transcript.updateChiefModelPickerState(pickerState)
                    }
                }
            }
        }
    }

    /// Meet Chief in the palette (`home.meetChief`): shows the card again and brings the Chief chat forward.
    public func bindMeetChief(into registry: ActionRegistry) {
        registry.bindEffect("home.meetChief") { [weak self, weak registry] invocation in
            self?.reopen()
            _ = registry?.perform("home.show", invocation: invocation)
            _ = registry?.perform("home.openChief", invocation: invocation)
            return .done
        }
    }

    /// Debug and capture tours (`debug.onboarding`).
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
