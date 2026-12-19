import AppKit
public import CmuxNextCompat
import struct CmuxNextDaemon.LoginEnvironment
public import CmuxNextDictation
import CmuxNextSettings

/// Routes ChatGPT (`openai`) and Gemini (`gemini`) composer dictation directly into cmux's
/// in-box ``DictationSession`` when an API key is available and no custom desktop shortcut
/// override (`agentPane.dictationShortcut`) is set, falling back to desktop handoff otherwise.
public struct AgentPaneCloudDictation {
    public init() {}
    /// Builds the app-wide credential store sharing `AppServices.loginKeychain`,
    /// `AccountsService`'s Keychain service (`storeID`), and the user's login-shell
    /// environment merged with `ProcessInfo.processInfo.environment`.
    public static func makeCredentialStore(
        loginKeychain: LoginKeychain,
        keychainService: String,
        fixtureHome: Bool = false
    ) -> SystemCloudDictationCredentialStore {
        if fixtureHome {
            return SystemCloudDictationCredentialStore(environmentOnly: SystemCloudDictationCredentialStore.defaultEnvironment)
        }
        return SystemCloudDictationCredentialStore(
            loginKeychain: loginKeychain,
            keychainService: keychainService,
            environment: Self.mergedLoginEnvironment
        )
    }

    /// Captures the user's login-shell environment (so keys exported in `~/.zshrc`/`~/.zprofile`
    /// work in Dock/Finder launches) and overlays `ProcessInfo.processInfo.environment`.
    private static nonisolated func mergedLoginEnvironment() async -> [String: String] {
        let processEnv = ProcessInfo.processInfo.environment
        guard let loginEnv = await LoginEnvironment.shared.capture() else {
            return processEnv
        }
        return loginEnv.merging(processEnv) { _, processValue in processValue }
    }

    /// Cloud provider backing `source`, ignoring shortcut overrides.
    static func provider(for source: AgentPaneDictationSource) -> CloudDictationProvider? {
        switch source {
        case .chatgpt: .openAI
        case .gemini: .gemini
        case .cmux, .macos, .claude, .wisprFlow, .superwhisper: nil
        }
    }

    /// Cloud provider eligible for direct in-box transcription under `setting`.
    /// An explicit `agentPane.dictationShortcut` override always routes to desktop handoff.
    static func provider(for setting: AgentPaneComposerSetting) -> CloudDictationProvider? {
        guard setting.dictationShortcut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return provider(for: setting.dictationSource)
    }

    /// Resolves a cloud dictation credential off the main actor when `setting` allows direct
    /// transcription, returning `nil` when desktop handoff should run instead.
    static func resolveCredential(
        for setting: AgentPaneComposerSetting,
        credentials: any CloudDictationCredentialResolving
    ) async -> CloudDictationCredential? {
        guard let provider = provider(for: setting) else { return nil }
        return await credentials.credential(for: provider)
    }

    /// Builds `dictation.sources` combining installed desktop dictation apps with directly
    /// transcribable cloud providers (ChatGPT / Gemini) whose API key is configured.
    ///
    /// A cloud provider with an API key is offered even when its desktop `.app` is not
    /// installed (`bundleId: ""`), while keeping the desktop app's `bundleId` when installed
    /// so the mic button still wears its icon.
    static func sources(
        handoff: AgentPaneDictationHandoff,
        credentials: any CloudDictationCredentialResolving
    ) async -> [[String: Any]] {
        let available = await credentials.availableProviders()
        return AgentPaneDictationHandoff.apps.compactMap { app in
            let bundleId = handoff.installed(app)
            let direct = provider(for: app.source).map { available.contains($0) } ?? false
            guard bundleId != nil || direct else { return nil }
            var entry: [String: Any] = [
                "id": app.source.rawValue,
                "bundleId": bundleId ?? "",
            ]
            if direct { entry["direct"] = true }
            return entry
        }
    }

    /// Handles `dictation.handoff`: starts direct in-box cloud dictation when `composer`
    /// selects ChatGPT or Gemini with an available API key and no custom shortcut override;
    /// otherwise falls back to ``AgentPaneDictationHandoff/reply(_:)``.
    static func respondHandoff(for model: AgentPaneModel) async -> [String: Any] {
        let composer = model.composer
        if let onDictation = model.onDictation,
           let credential = await resolveCredential(
               for: composer,
               credentials: model.cloudDictationCredentials
           ),
           model.composer == composer {
            onDictation(.startCloud(credential))
            return AgentPaneReply.success()
        }
        return model.dictationHandoff.reply(model.composer)
    }

    /// Handles `dictation.sources`: returns installed apps plus credential-backed cloud sources
    /// and registers only non-empty installed bundle ids with ``AttachmentSourceIcons``.
    static func respondSources(for model: AgentPaneModel) async -> [String: Any] {
        let list = await sources(
            handoff: model.dictationHandoff,
            credentials: model.cloudDictationCredentials
        )
        let installedBundles = list.compactMap { entry -> String? in
            guard let id = entry["bundleId"] as? String, !id.isEmpty else { return nil }
            return id
        }
        model.sourceIcons.noteDictationApps(installedBundles)
        return AgentPaneReply.success(["sources": list])
    }

    /// Handles Toggle Dictation (shortcut / palette / menu) for an ``AgentPaneView``:
    /// starts direct in-box cloud dictation asynchronously when eligible, or runs desktop handoff.
    static func toggle(
        in view: AgentPaneView,
        from event: NSEvent?,
        byPerson: Bool
    ) {
        let model = view.model
        model.hostTouch.mark("dictation")
        if model.composer.dictationSource == .macos { view.focusChat() }
        if !view.dictation.phase.isStartable {
            view.dictation.toggle(from: event)
            return
        }
        if event?.type == .keyDown, event?.isARepeat == true { return }
        // A second press while credential resolution is in flight cancels the pending start.
        if view.dictation.isResolvingCloud {
            view.dictation.cancelCloudResolve()
            return
        }
        let person = byPerson && (event ?? NSApp.currentEvent).map {
            AgentPanePersonInput.isPerson($0, sources: view.eventSources)
        } == true
        let composer = model.composer
        if provider(for: composer) != nil {
            view.dictation.resolveAndStartCloud(
                event: event,
                resolve: { await resolveCredential(for: composer, credentials: model.cloudDictationCredentials) },
                onCredential: { [weak view] credential, releasedDuringResolve in
                    guard let view, view.model.composer == composer else { return }
                    if releasedDuringResolve {
                        view.dictation.handle(.startCloud(credential))
                    } else {
                        view.dictation.toggle(from: event, cloud: credential)
                    }
                },
                onFallback: { [weak view] in
                    guard let view, view.model.composer == composer else { return }
                    finishHandoff(in: view, composer: composer, event: event, person: person)
                }
            )
            return
        }
        finishHandoff(in: view, composer: composer, event: event, person: person)
    }

    private static func finishHandoff(
        in view: AgentPaneView,
        composer: AgentPaneComposerSetting,
        event: NSEvent?,
        person: Bool
    ) {
        let handOff = person || composer.dictationSource == .cmux
        switch handOff ? view.model.dictationHandoff.handOff(composer) : .notPersons {
        case nil: return
        case .ownDictation: view.dictation.toggle(from: event)
        case let failure?:
            if view.pageEvents?.publish(.dictationHandoff(failure: AgentPaneDictationHandoff.code(failure))) != true {
                NSSound.beep()
            }
        }
    }
}

extension AgentPaneDictation {
    var isResolvingCloud: Bool { cloudResolveTask != nil }

    /// Resolves a cloud dictation credential off the main actor while tracking whether a
    /// push-to-talk shortcut key was released during resolution so we never arm a stale hold.
    func resolveAndStartCloud(
        event: NSEvent? = nil,
        resolve: @escaping () async -> CloudDictationCredential?,
        onCredential: @escaping (CloudDictationCredential, Bool) -> Void,
        onFallback: @escaping () -> Void
    ) {
        cancelCloudResolve()
        final class ReleaseTracker { var released = false }
        let tracker = ReleaseTracker()
        if let press = freshShortcutPress(event) {
            let keyCode = press.keyCode
            let chord = Self.shortcutChord(press.modifierFlags)
            cloudResolveMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp, .flagsChanged]) { incoming in
                if incoming.type == .keyUp, incoming.keyCode == keyCode {
                    tracker.released = true
                } else if incoming.type == .flagsChanged, !Self.shortcutChord(incoming.modifierFlags).isSuperset(of: chord) {
                    tracker.released = true
                }
                return incoming
            }
        }
        // task-owner: stored in cloudResolveTask; cancelled on close(), cancel(), or next toggle
        cloudResolveTask = Task<Void, Never> { [weak self] in
            let credential = await resolve()
            guard let self, !Task.isCancelled else { return }
            self.endCloudResolveMonitor()
            self.cloudResolveTask = nil
            guard self.phase.isStartable else { return }
            if let credential {
                onCredential(credential, tracker.released)
            } else {
                onFallback()
            }
        }
    }

    static func cloudFailureMessage(_ kind: CloudDictationFailureKind) -> String {
        switch kind {
        case .invalidAPIKey:
            String(localized: "agentPane.dictation.cloudInvalidKey", defaultValue: "Your API key was rejected. Check your key in Settings > Accounts.", bundle: .localizedModule)
        case .rateLimited:
            String(localized: "agentPane.dictation.cloudRateLimited", defaultValue: "Transcription rate limit or quota reached. Wait a moment or check your provider billing.", bundle: .localizedModule)
        case .audioTooLong:
            String(localized: "agentPane.dictation.cloudAudioTooLong", defaultValue: "Recording is too long for cloud transcription.", bundle: .localizedModule)
        case .timedOut:
            // retry-prompt-ok: re-sends a paid cloud transcription request the person started
            String(localized: "agentPane.dictation.cloudTimedOut", defaultValue: "Cloud transcription timed out. Check your connection and try again.", bundle: .localizedModule)
        case .contentBlocked:
            String(localized: "agentPane.dictation.cloudContentBlocked", defaultValue: "The provider blocked transcription for this recording.", bundle: .localizedModule)
        case .requestFailed:
            // retry-prompt-ok: re-sends a paid cloud transcription request the person started
            String(localized: "agentPane.dictation.cloudFailed", defaultValue: "Cloud transcription failed. Check your connection and try again.", bundle: .localizedModule)
        }
    }
}
