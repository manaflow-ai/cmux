import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextDiff
import CmuxNextSettings
import Observation

/// The cmux.json keys every agent page shows, followed for ``AgentTabs``: `labs.previewFeatures`, `agentPane.needsYou.enabled`,
/// `agentPane.editedFiles.*`, `agentPane.showContextUsage`, `agentPane.spellChecking`, `diff.colors` and the Debug Settings
/// toggles `agent.reasoningSlider`/`agent.reasoningSliderStyle`/`agentPane.debug.sidebarPreviewVariant`. Each change reaches every open view; a new view gets the current
/// values (``apply(to:)``).
final class AgentPanePageSettings {
    private(set) var previewFeatures = false; private(set) var liveTree = false
    private(set) var editedFiles = AgentPaneEditedFilesSetting.fallback
    private(set) var zoom = AgentPaneZoomSetting.fallback
    private(set) var composer = AgentPaneComposerSetting.fallback
    private(set) var sidebarPreviewVariant = AgentPaneSidebarPreviewVariant.card
    /// Diff Colors (`diff.colors`), for the Changes view's added and removed lines.
    private(set) var diffColors = "theme"
    /// Settings > Advanced > Experiments, every `experiments.*` switch (CmuxConfigSnapshot.experimentSwitches).
    private(set) var experiments: [String: Bool] = [:]
    /// The chat's look (`agentPane.display.*` and the Markdown viewer keys it follows).
    private(set) var display = AgentPaneDisplaySetting.fallback
    private var displayObservation: Task<Void, Never>?
    private let fontFaces = ChatFontFaces.Loader()
    private let prefRegistrar = SettingsPrefRegistrar()
    private var reasoningSliderObservation: Task<Void, Never>?
    private var sidebarPreviewVariantObservation: Task<Void, Never>?
    private var diffColorsObservation: Task<Void, Never>?
    /// Where the composer's Hide or Show Context Usage writes (``setComposer(_:_:)``).
    private weak var settings: SettingsController?

    /// Follows both keys in `settings`; `push` runs after each change, to reach the open views.
    func follow(_ settings: SettingsController, push: @escaping () -> Void) {
        prefRegistrar.removeAll()
        for task in [reasoningSliderObservation, sidebarPreviewVariantObservation, diffColorsObservation, displayObservation] { task?.cancel() }
        self.settings = settings
        AgentPaneSuggestedTasks.shared.setting = { [weak settings] in settings?.prefs.slice(\.sessions).promptSuggestions ?? SessionSettings.promptSuggestionsDefault }
        AgentPaneTunables.needsYouInstalled = { [weak settings] in settings?.prefs.slice(\.agentPaneNeedsYouEnabled) ?? false }
        prefRegistrar.onChange(settings, \.previewFeatures) { [weak self] in self?.previewFeatures = $0; push() }
        prefRegistrar.onChange(settings, \.liveTree) { [weak self] in self?.liveTree = $0; push() }
        prefRegistrar.onChange(settings, \.experimentSwitches) { [weak self] in self?.experiments = $0; push() }
        prefRegistrar.onChange(settings, \.agentPaneEditedFiles) { [weak self] in self?.editedFiles = $0; push() }
        prefRegistrar.onChange(settings, \.agentPaneZoom) { [weak self] in self?.zoom = $0; push() }
        prefRegistrar.onChange(settings, \.agentPaneComposer) { [weak self] value in
            guard let self else { return }
            self.composer = value.keepingDebugToggles(of: self.composer)
            push()
        }
        // task-owner: lives as long as the tabs; event-driven (Observation)
        reasoningSliderObservation = Task { [weak self] in
            for await on in ObservationStream({ (AgentPaneTunables.reasoningSlider.value, AgentPaneTunables.reasoningSliderStyle.value) }) {
                guard let self else { return }
                (composer.reasoningSlider, composer.reasoningSliderStyle) = (on.0, on.1.rawValue)
                push()
            }
        }
        // task-owner: lives as long as the tabs; event-driven (Observation)
        sidebarPreviewVariantObservation = Task { [weak self] in
            for await on in ObservationStream({ AgentPaneTunables.sidebarPreviewVariant.value }) {
                guard let self else { return }
                sidebarPreviewVariant = on
                push()
            }
        }
        AgentPaneComposerSetting.followLook(push) // Debug Settings' plain footer look
        // task-owner: lives as long as the tabs; event-driven (Observation)
        diffColorsObservation = Task { [weak self] in
            for await value in ObservationStream({ settings.fileRoot[DiffPrefKey.section]?["colors"] }) {
                guard let self else { return }
                diffColors = value.flatMap { DiffPrefKey.accepts("colors", $0) ? $0.stringValue : nil } ?? "theme"
                push()
            }
        }
        followDisplay(settings, push: push)
    }

    /// Follows the chat's look; split from ``follow(_:push:)``, which is at its size limit.
    private func followDisplay(_ settings: SettingsController, push: @escaping () -> Void) {
        // task-owner: lives as long as the tabs; event-driven (Observation)
        displayObservation = Task { [weak self] in
            for await (inputs, lookRoot) in ObservationStream({ (settings.chatDisplayInputs, settings.prefs.appliedSlice(\.root)) }) {
                guard let fontFaces = self?.fontFaces else { return }
                let value = await AgentPaneDisplaySetting.read(fileRoot: inputs.root, lookRoot: lookRoot,
                                                               managedHarnessPlacement: inputs.managedHarnessPlacement,
                                                               fontFaces: fontFaces)
                guard let self, value != display else { continue }
                display = value
                push()
            }
        }
    }

    /// The Text & Width popover's write: one `agentPane.display.*` key at `path`, nil removes it.
    /// The observation above then pushes the new look to every page.
    func setDisplay(_ path: [String], _ value: JSONValue?) async throws {
        try await settings?.setSetting(at: path, to: value, by: .caller("page"))
    }

    /// The composer's Hide or Show Context Usage and Hide dictation button: writes the flag at
    /// `path` (`agentPane.showContextUsage`, `agentPane.showDictation`), which the observation
    /// above then pushes to every page.
    func setComposer(_ path: [String], _ show: Bool) async throws {
        guard let settings else { return }
        let writer: SettingWriter = path == AgentPaneComposerSetting.scrollToBottomOnSendPath ? .user : .caller("page")
        try await settings.setSetting(at: path, to: .bool(show), by: writer)
    }

    /// Gives `view` the current values (the view pushes only a change).
    func apply(to view: AgentPaneView) {
        view.previewFeatures = previewFeatures; view.liveTree = liveTree
        view.editedFiles = editedFiles
        view.zoom = zoom
        sidebarPreviewVariant.push(to: view)
        composer.push(to: view)
        view.pushDiffColors(diffColors)
        // `sessions.allowFullAccess`, read per frame by the transport: a change applies at the next mode switch.
        view.model.transport.allowsFullAccess = { [weak self] in self?.settings?.snapshot.sessions.allowsFullAccess ?? true }
        view.pushDisplay(display)
        view.pushExperiments(experiments)
    }
}
