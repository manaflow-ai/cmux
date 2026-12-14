import AppKit
import CmuxNextDictation
import CmuxNextSettings

/// Routes ChatGPT (`openai`) and Gemini (`gemini`) composer dictation directly into cmux's
/// in-box ``DictationSession`` when an API key is available and no custom desktop shortcut
/// override (`agentPane.dictationShortcut`) is set, falling back to desktop handoff otherwise.
enum AgentPaneCloudDictation {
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
        if let onDictation = model.onDictation,
           let credential = await resolveCredential(
               for: model.composer,
               credentials: model.cloudDictationCredentials
           ) {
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
        let person = byPerson && (event ?? NSApp.currentEvent).map {
            AgentPanePersonInput.isPerson($0, sources: view.eventSources)
        } == true
        let composer = model.composer
        if provider(for: composer) != nil {
            view.dictation.resolveAndStartCloud(
                resolve: { await resolveCredential(for: composer, credentials: model.cloudDictationCredentials) },
                onCredential: { [weak view] credential in
                    view?.dictation.toggle(from: event, cloud: credential)
                },
                onFallback: { [weak view] in
                    guard let view else { return }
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
    /// Resolves a cloud dictation credential off the main actor, then starts either
    /// direct cloud dictation or the desktop fallback if still startable and uncancelled.
    func resolveAndStartCloud(
        resolve: @escaping @MainActor () async -> CloudDictationCredential?,
        onCredential: @escaping @MainActor (CloudDictationCredential) -> Void,
        onFallback: @escaping @MainActor () -> Void
    ) {
        cancelCloudResolve()
        // task-owner: stored in cloudResolveTask; cancelled on close(), cancel(), or next start
        cloudResolveTask = Task { [weak self] in
            let credential = await resolve()
            guard let self, !Task.isCancelled else { return }
            self.cloudResolveTask = nil
            guard self.phase.isStartable else { return }
            if let credential {
                onCredential(credential)
            } else {
                onFallback()
            }
        }
    }
}
