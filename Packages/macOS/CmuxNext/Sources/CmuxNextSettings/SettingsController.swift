public import CmuxNextActions
public import CmuxNextDesign
public import Foundation
public import Observation

/// Loads `~/.config/cmux-next/cmux-next.json`, applies it to `DesignSettings` and the
/// action registry, and re-applies on every change to the file (kernel file
/// events, no polling). Writes go through `file` to the daemon's settings owner (`writer`) and come
/// back through the watcher, so the file stays the single source of truth.
///
/// App entry point:
/// ```swift
/// let settings = SettingsController(writer: SettingsEditSender(daemon.settingsFile.edit(json:file:)), registry: registry)
/// settings.start()   // loads once, then watches
/// ```
@MainActor
@Observable
public final class SettingsController {
    /// Serialized, off-main file reads and the writes it sends to the writer (also backs `settings.get/set`).
    @ObservationIgnored public let file: CmuxConfigFile
    /// Diagnostics from the last load: bad values, unknown action IDs, unsupported chords, and shortcut conflicts.
    public private(set) var diagnostics: [SettingsDiagnostic] = []
    /// The sidebar's `workspaceGroups.byCwd` answers per anchor folder; a new config clears them (RFD 0226 section 5, item 4).
    @ObservationIgnored public let groupEntries = WorkspaceGroupConfig.EntryCache()
    /// The last snapshot that loaded (even if nothing changed).
    public private(set) var snapshot: CmuxConfigSnapshot = .empty
    /// The dotted key the palette previews now (`preview`), or nil.
    public internal(set) var previewingKey: String?
    /// The snapshot a preview shows, or nil while none does (`preview`).
    public internal(set) var previewSnapshot: CmuxConfigSnapshot?
    /// The settings in effect: a preview's snapshot while one shows, else the loaded one. Live appearance the applier does not own (themes, the accent) follows this, so a preview shows.
    public var applied: CmuxConfigSnapshot { previewSnapshot ?? snapshot }
    /// Number of completed loads; tests and the App can await changes by it.
    public private(set) var loadCount = 0
    /// Number of loads that changed what the controller holds (the snapshot, the managed keys, the
    /// theme files). A load that found nothing new (each app activation asks for one) leaves it, so
    /// what is built from those keeps until it moves (`SettingsPaletteSource.rows`).
    @ObservationIgnored public private(set) var appliedCount = 0
    /// Keys an MDM profile or the team policy manages (dotted key -> manager).
    public private(set) var managedKeys: [String: ManagedSource] = [:]
    /// Managed policy keys that are not settings (`EnrollmentToken`, `DisabledFeatures`, ...).
    public private(set) var managedChatRoots: [String] = []
    /// Managed policy values outside the settings schema.
    public private(set) var managedPolicy: [String: JSONValue] = [:]
    /// The user's own cmux-next.json document; `snapshot.root` is the effective one.
    public private(set) var fileRoot: JSONValue = .object([:])
    /// The app's native confirmation for a socket write of a user-only key (`cmux settings set
    /// --confirm`): it shows a sheet that names the key and value and needs a real click or key.
    @ObservationIgnored public var userOnlyConfirmation: (@MainActor (String, JSONValue?) async -> Bool)?
    /// The Ghostty config files' own `background-blur` (C encoding), before cmux.json's: an
    /// opacity write with Material unset names the material it gives, and an opacity reset drops
    /// only that material (`WindowBackgroundSetting.linkedEdits`). Nil reads as no blur.
    @ObservationIgnored public var ghosttyBackgroundBlur: (@MainActor () -> Int)?
    /// Called just before `setSetting` makes a write by the person (`SettingWriter/user`: the
    /// Settings window, a user-origin action, the app's own asks, a call a native confirmation
    /// approved), with the descriptor and the value (nil: removed). It may return an undo, which
    /// runs when the file write then fails, so state recorded for the write never outlives it.
    /// A file edit, a synced cmux-next.json or a caller other than the person never calls it, so
    /// the hang reports controller records this Mac's consent from it alone.
    @ObservationIgnored public var userWillWrite: (@MainActor (SettingDescriptor, JSONValue?) -> (@MainActor () -> Void)?)?
    /// Font families written lately to a font family setting (`setSetting`), newest first.
    @ObservationIgnored public var recentFonts = RecentFonts()
    /// Device-scoped values of the managing team's policy; set with `setTeamPolicy`.
    public internal(set) var teamPolicy: TeamPolicyLayer = .none
    /// The theme file `appearance.themeFile` names, as the last load read it (nil: none named).
    public private(set) var themeFile: ThemeFileOverlay?
    /// Every theme file in `~/.config/cmux-next/themes`, name to text, as the last load read them (the
    /// palette's and Settings' list, and what a preview of one applies with no disk read).
    public private(set) var themeFileSources: [String: String] = [:]
    /// The effective settings under the theme file (`snapshot.root` before it applies), so a preview
    /// of another theme file starts from them.
    @ObservationIgnored var rootUnderThemeFile: JSONValue = .object([:])
    /// The active theme file's last text that parsed, which a save that does not parse keeps applying.
    @ObservationIgnored fileprivate var lastGoodThemeFile: SettingsLoadInputs.ThemeFile?
    /// Resolves a theme file's `slots` (name, text) to slot id and variant id: the app asks the
    /// daemon (`theme.slots.resolve`), which checks them. Nil leaves `DesignSettings.themeSlots` alone.
    @ObservationIgnored public var resolveThemeSlots: (@MainActor @Sendable (_ name: String, _ text: String) async -> [String: String])?
    /// The theme file text the slots were last asked for, and the ask in flight.
    @ObservationIgnored fileprivate var themeSlotsAsked: (input: SettingsLoadInputs.ThemeFile?, task: Task<Void, Never>?)?

    @ObservationIgnored let applier: SettingsApplier
    /// The active theme file's own font files, registered while it applies.
    @ObservationIgnored let themeFonts = ThemeFonts()
    @ObservationIgnored private var diagnosticToasts: SettingsDiagnosticToasts?
    @ObservationIgnored private var watcher: ConfigFileWatcher?
    /// Watches the active theme file and the themes folder (`ThemeFileSetting`).
    @ObservationIgnored var themeWatchers: (name: String?, watchers: [ConfigFileWatcher])?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    /// Where each reload's time went (`debug.themes` "reload"; ThemeReloadTimeline).
    @ObservationIgnored public let reloadTimeline = ThemeReloadTimeline()
    @ObservationIgnored private var reloadRequested = false
    @ObservationIgnored private var lastSource: SettingsLoadInputs?
    @ObservationIgnored var sidebarLooksFolder = SidebarLookPreset.bundledFolder
    @ObservationIgnored let managedReader: any ManagedPreferenceReader
    @ObservationIgnored let managedWatchFiles: [URL]
    /// Fill keys no layer sets (``SettingsBuildDefaults``); the launch read's unless given.
    @ObservationIgnored let buildDefaults: SettingsBuildDefaults
    @ObservationIgnored var managedWatchers: [ConfigFileWatcher] = []
    @ObservationIgnored var statusTarget: (url: URL, context: ManagedStatusReport.Context)?
    @ObservationIgnored var lastStatusBody: JSONValue?
    @ObservationIgnored private var loadWaiters: [LoadWaiter] = []
    /// ``onEveryLoad(_:)``'s calls, in the order they were added.
    @ObservationIgnored private var loadHooks: [@MainActor () -> Void] = []
    /// The launch's read (`readAtLaunch`), adopted by the first load.
    @ObservationIgnored private var launchRead: LaunchRead?
    /// Writes `appearance.fontSmoothing` to the app's defaults on each load (the app's controller only).
    @ObservationIgnored private let appliesFontSmoothing: Bool
    /// Writes `setSetting` validated and made, by dotted key (tests check
    /// that palette actions write through it).
    @ObservationIgnored var validatedWrites: [String: Int] = [:]

    private struct LoadWaiter {
        let token: UUID
        let count: Int
        let continuation: CheckedContinuation<Void, Never>
    }

    /// `writer` takes every write of the file (the app: the home daemon's settings owner); nil refuses them.
    /// `resolveThemeSlots` sets ``resolveThemeSlots``.
    public init(
        writer: (any SettingsFileWriter)? = nil,
        registry: ActionRegistry,
        design: DesignSettings = .shared,
        fileURL: URL = CmuxConfigFile.defaultURL(),
        managedReader: any ManagedPreferenceReader = ManagedPreferenceLocation.defaultReader(),
        managedWatchFiles: [URL] = ManagedPreferenceLocation.watchedFiles(),
        launch: LaunchRead? = nil,
        buildDefaults: SettingsBuildDefaults? = nil,
        resolveThemeSlots: (@MainActor @Sendable (_ name: String, _ text: String) async -> [String: String])? = nil
    ) {
        self.file = CmuxConfigFile(url: fileURL, writer: writer)
        self.resolveThemeSlots = resolveThemeSlots
        self.launchRead = launch
        self.appliesFontSmoothing = launch?.appliesFontSmoothing ?? false
        self.buildDefaults = buildDefaults ?? launch?.buildDefaults ?? .none
        self.applier = SettingsApplier(design: design, registry: registry)
        self.managedReader = managedReader
        self.managedWatchFiles = managedWatchFiles
    }

    /// Loads the file now and starts watching it. `announcingDiagnostics`: the app also tells the
    /// person about a value it ignores (`SettingsDiagnosticToasts`); tests leave it off.
    /// `rotatingFavoriteThemes`: the app's launch turns to the next starred theme when Rotate Starred
    /// Themes says so (`rotateFavoriteThemeAtLaunch`); tests leave it off.
    /// A launch that made the settings file from nothing (``readAtLaunch(file:buildDefaults:)``) starts
    /// the window on Glass (`startFreshInstallOnGlass`).
    /// `untilWritable` returns once the writer can take a write (the app: the home daemon is live);
    /// those two launch writes wait for it (``launchWrite(after:_:)``). Nil: they go at once.
    public func start(announcingDiagnostics: Bool = false, rotatingFavoriteThemes: Bool = false,
                      untilWritable: (@MainActor @Sendable () async -> Void)? = nil) {
        guard watcher == nil else { return }
        if announcingDiagnostics, diagnosticToasts == nil {
            let toasts = SettingsDiagnosticToasts(registry: applier.registry)
            diagnosticToasts = toasts
            toasts.follow(self)
        }
        let watcher = ConfigFileWatcher(url: file.url) { [weak self, timeline = reloadTimeline] in
            timeline.watcherFired(); Task { @MainActor in self?.requestReload() }
        }
        self.watcher = watcher
        watcher.start()
        startManagedWatchers()
        watchThemeFiles(named: ThemeFileSetting.name(in: snapshot.root))
        let freshInstall = launchRead?.createdEmptyFile == true // loadNow lets the launch read go
        if loadCount == 0 { loadNow() } else { requestReload() }
        if rotatingFavoriteThemes { rotateFavoriteThemeAtLaunch(root: snapshot.root, untilWritable: untilWritable) }
        // A task, so it reads the Ghostty blur after the launch that called this set its reader.
        if freshInstall {
            Task { [weak self] in
                guard let self else { return }
                try? await Self.launchWrite(after: untilWritable) { try await self.startFreshInstallOnGlass() }
            }
        }
    }

    /// Runs a launch write once `untilWritable` returns, and once more after it returns again when
    /// the writer was gone by then (``SettingsWriterDisconnected``: nothing was written).
    static func launchWrite(after untilWritable: (@MainActor @Sendable () async -> Void)?,
                            _ body: @MainActor () async throws -> Void) async throws {
        await untilWritable?()
        do {
            try await body()
        } catch is SettingsWriterDisconnected {
            await untilWritable?()
            try await body()
        }
    }

    public func stop() {
        watcher?.stop()
        watcher = nil
        themeWatchers?.watchers.forEach { $0.stop() }
        themeWatchers = nil
        stopManagedWatchers()
        reloadTask?.cancel()
        reloadTask = nil
    }

    /// Reloads now and waits until the load has applied.
    public func reload() async {
        let target = loadCount + 1
        lastSource = nil
        requestReload()
        await waitForLoad(atLeast: target)
    }

    /// Suspends until at least `count` loads have completed, or the task
    /// is cancelled.
    public func waitForLoad(atLeast count: Int) async {
        // A cancelled caller returns without registering a waiter or
        // spawning the cancellation hop below.
        guard loadCount < count, !Task.isCancelled else { return }
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || loadCount >= count {
                    continuation.resume()
                } else {
                    loadWaiters.append(LoadWaiter(token: token, count: count, continuation: continuation))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeWaiter(token) }
        }
    }

    /// Runs `body` in every later load itself, before it changes ``snapshot`` or ``loadCount``, on the
    /// main actor: nothing can read the new settings first. For a check that must never lag a load (a
    /// consent grant the Labs switch gates); everything else observes ``snapshot``. Ends with the controller.
    public func onEveryLoad(_ body: @escaping @MainActor () -> Void) {
        loadHooks.append(body)
    }

    private func resumeWaiter(_ token: UUID) {
        guard let index = loadWaiters.firstIndex(where: { $0.token == token }) else { return }
        loadWaiters.remove(at: index).continuation.resume()
    }

    // MARK: - Writing

    /// Writes `value` at a dotted or array key path. The watcher applies it. A retired key is
    /// refused as `SettingRetired`, as ``setSetting(at:to:by:)`` refuses it: a caller's raw write for a
    /// key outside the schema (Toggle Setting) must not set it again.
    public func set(_ value: JSONValue, at path: [String]) async throws {
        if SettingsSchema.isRetired(path) { throw SettingRetired(key: path.joined(separator: ".")) }
        try await file.set(value, at: path)
        // Atomic replacement can race the vnode event on the old inode. The
        // writer already knows the newest source exists, so drive the same
        // reload path and wait for it to apply even when that event is
        // coalesced away.
        await reloadAfterWrite()
    }

    /// Whether something other than the row's default fills `key` when cmux-next.json leaves it
    /// unset, so only a value in the file keeps the person's pick of the default: MDM recommended or
    /// the team's default, under the key or an older name (`EffectiveSettings.legacyKeys`), an older
    /// name in the file itself (classic's `browser.openTerminalLinksInCmuxBrowser`), or a reader with
    /// its own fallback (`SettingsSchema.unsetIsNotDefault`).
    func layerBelowFileSets(_ key: String) -> Bool {
        let older = EffectiveSettings.legacyKeys.filter { $0.value == key }.map(\.key)
        return ([key] + older).contains { lastSource?.managed.recommended[$0] != nil || teamPolicy.defaults[$0] != nil }
            || older.contains { fileRoot.value(at: CmuxConfigFile.keyPath(from: $0)) != nil }
            || lastSource?.sidebarLookOverridesDefault(for: key) == true
            || SettingsSchema.unsetIsNotDefault(key)
    }

    /// Writes a shortcut override for `id`; nil unbinds it.
    public func setShortcut(_ shortcut: Shortcut?, for id: ActionID) async throws {
        let value: JSONValue = shortcut.map { .string(ShortcutBindingFormat.configString(SettingsApplier.stroke(for: $0))) } ?? .null
        try await set(value, at: ["shortcuts", "bindings", id.rawValue])
    }

    /// Writes `keys` (each one key or a two-key chord) as `id`'s binding:
    /// one key, a chord, or `{"any": [...]}` for several (a repeated key
    /// counts once); none unbinds it.
    public func setShortcuts(_ keys: [[Shortcut]], for id: ActionID) async throws {
        let bindings = keys.map { key in
            key.count == 2 ? ShortcutBinding.chord(SettingsApplier.stroke(for: key[0]), SettingsApplier.stroke(for: key[1]))
                : .stroke(SettingsApplier.stroke(for: key[0]))
        }.reduce(into: [ShortcutBinding]()) { if !$0.contains($1) { $0.append($1) } }
        let binding = bindings.count > 1 ? ShortcutBinding.alternates(bindings) : bindings.first ?? .unbound
        try await set(ShortcutBindingFormat.configValue(binding), at: ["shortcuts", "bindings", id.rawValue])
    }

    /// Removes the override for `id`, restoring its default shortcut.
    public func resetShortcut(for id: ActionID) async throws {
        try await file.remove(["shortcuts", "bindings", id.rawValue])
        try await file.remove(["shortcuts", id.rawValue])
        await reloadAfterWrite()
    }

    /// Writes `browser.defaultEngine` through `setSetting`.
    public func setBrowserDefaultEngine(_ engine: BrowserDefaultEngine) async throws {
        try await setSetting(at: BrowserDefaultEngine.configPath, to: .string(engine.rawValue), by: .currentRun())
    }

    /// Writes `browser.showBookmarksBar` through `setSetting`; off removes
    /// the key (the default).
    public func setShowBookmarksBar(_ show: Bool) async throws {
        try await setSetting(at: BookmarksBarSetting.configPath, to: show ? .bool(true) : nil, by: .currentRun())
    }

    /// Writes `browser.hibernation` ("off", "moderate", "aggressive" or
    /// minutes) through `setSetting`.
    public func setBrowserHibernation(_ mode: BrowserHibernationSetting.Mode) async throws {
        try await setSetting(at: BrowserHibernationSetting.configPath, to: BrowserHibernationSetting(mode: mode).configValue, by: .currentRun())
    }

    /// Writes `browser.hibernationExclusions` with `host` added ("Never Hibernate This Site")
    /// through `setSetting`; does nothing when an exclusion already matches it. Returns the
    /// setting with the host added.
    @discardableResult
    public func addBrowserHibernationExclusion(host: String) async throws -> BrowserHibernationSetting {
        let current = snapshot.browserHibernation
        let next = current.addingExclusion(host: host)
        guard next != current else { return current }
        try await setSetting(at: BrowserHibernationSetting.exclusionsPath, to: .array(next.exclusions.map(JSONValue.string)), by: .currentRun())
        return next
    }

    /// Writes `browser.keepNeighborTabsAwake` (0...3) through `setSetting`;
    /// the default (1) removes the key.
    public func setKeepNeighborTabsAwake(_ radius: Int) async throws {
        let value: JSONValue? = Double(radius) == BrowserHibernationSetting.neighborRadiusDefault ? nil : .number(Double(radius))
        try await setSetting(at: BrowserHibernationSetting.neighborRadiusPath, to: value, by: .currentRun())
    }

    /// Writes `ui.animationSpeed` through `setSetting`.
    public func setAnimationSpeed(_ speed: MotionSpeed) async throws {
        try await setSetting(at: AnimationSpeedSetting.configPath, to: .string(speed.rawValue), by: .currentRun())
    }

    /// Writes `window.titlebar` through `setSetting`; the default
    /// ("minimal") removes the key, and the `window` object when it empties.
    public func setTitlebar(_ style: TitlebarStyle) async throws {
        try await setSetting(at: WindowTitlebarSetting.configPath, to: style == WindowTitlebarSetting.fallback ? nil : .string(style.rawValue), by: .currentRun())
    }

    /// Writes `appearance.density` through `setSetting` (the Settings
    /// window, the palette and onboarding all land here).
    public func setDensity(_ density: Density) async throws {
        try await setSetting(at: ["appearance", "density"], to: .string(density.rawValue), by: .currentRun())
    }

    // MARK: - Loading

    /// Applies a completed controller write before returning to its caller.
    /// The file watcher remains responsible for edits made by other writers.
    func reloadAfterWrite() async {
        lastSource = nil
        await loadOnce()
    }

    /// Coalesces bursts of file events into one load of the latest content.
    func requestReload() {
        reloadTimeline.mark(.main)
        reloadRequested = true
        guard reloadTask == nil else { return }
        reloadTask = Task { [weak self] in
            while let self, self.reloadRequested {
                self.reloadRequested = false
                await self.loadOnce()
            }
            self?.reloadTask = nil
        }
    }

    private func loadOnce() async {
        let (file, reader, team, lastGood, builds) = (file, managedReader, teamPolicy, fileRoot, buildDefaults)
        let (valid, lastTheme, looksFolder) = (Self.validValues, lastGoodThemeFile, sidebarLooksFolder)
        let loaded = await Task.detached {
            let managed = reader.read()
            let source: Result<String, any Error>
            do { source = .success(try await file.source()) } catch { source = .failure(error) }
            return Self.loaded(source, managed: managed, team: team, lastGood: lastGood, valid: valid,
                               configDirectory: file.url.deletingLastPathComponent(), buildDefaults: builds, lastGoodTheme: lastTheme,
                               sidebarLooksFolder: looksFolder)
        }.value
        reloadTimeline.mark(.read)
        adopt(loaded)
        reloadTimeline.mark(.applied)
    }

    /// The launch's first load, on the calling thread: the first window
    /// draws in the file's appearance, never a frame of the defaults first.
    private func loadNow() {
        if let launch = launchRead {
            launchRead = nil
            return adopt(launch.loaded)
        }
        let source = Result { try CmuxConfigFile.source(at: file.url) }
        adopt(Self.loaded(source, managed: managedReader.read(), team: teamPolicy, lastGood: fileRoot, valid: Self.validValues,
                          configDirectory: file.url.deletingLastPathComponent(), buildDefaults: buildDefaults,
                          lastGoodTheme: lastGoodThemeFile, listingThemes: false, sidebarLooksFolder: sidebarLooksFolder))
    }

    /// The launch's first load, read before the controller exists so the
    /// terminal runtime starts in the file's appearance; the controller
    /// adopts it (`init(launch:)`) instead of reading the file again.
    public nonisolated struct LaunchRead: Sendable {
        fileprivate let loaded: Loaded
        public let fileURL: URL
        let buildDefaults: SettingsBuildDefaults
        /// This launch made the settings file from nothing (`CmuxConfigFile.LaunchFile`): a fresh install.
        var createdEmptyFile = false
        /// The app's own launch read: each load writes `appearance.fontSmoothing` to the app's defaults.
        var appliesFontSmoothing = false
        public var snapshot: CmuxConfigSnapshot { loaded.snapshot }
    }

    /// ``readAtLaunch(fileURL:managedReader:buildDefaults:)`` of the launch's file, remembering whether
    /// the launch made it from nothing, so ``start(announcingDiagnostics:rotatingFavoriteThemes:)``
    /// starts a fresh install's window on Glass.
    ///
    /// It also applies `appearance.fontSmoothing` to the app's defaults (``ProcessFontSmoothing/apply(_:to:)``):
    /// the app calls this before its first window, and AppKit fixes its text weight at its first text draw.
    /// A controller made with this read writes the setting again on each change, so the next launch
    /// starts with it (part of the process reads the saved value before this runs).
    public static func readAtLaunch(file: CmuxConfigFile.LaunchFile, buildDefaults: SettingsBuildDefaults = .none) -> LaunchRead {
        appliedAtLaunch(launchRead(file: file, managedReader: ManagedPreferenceLocation.defaultReader(), buildDefaults: buildDefaults,
                                   valid: validValues))
    }

    /// The launch's read, started off the main thread at the top of `main` while AppKit starts: the
    /// settings file made when missing (``CmuxConfigFile/launchFile()``), read and parsed with the managed
    /// preferences and the active theme file. The launch awaits it before its first window and passes it to
    /// ``appliedAtLaunch(_:)``, so the main thread reads no settings file before its first frame.
    ///
    /// `mark` names each step as it ends (`settings_read.*` launch marks, from the detached task's thread): the
    /// launch waits 289-557 ms on this read past `app.cloud_env_awaited` (dock gamut at 849237d8), and the marks
    /// say which step that is.
    public static func startLaunchRead(buildDefaults: SettingsBuildDefaults,
                                       mark: @escaping @Sendable (String) -> Void = { _ in }) -> Task<LaunchRead, Never> {
        let valid = validValues
        // concurrency-allow: the launch's settings file read runs detached, off the main actor, while AppKit starts.
        // The managed reader is made there too: `defaultReader()` lists every published key, and its first use builds
        // `SettingsSchema.all` (a lazy static, ~41 ms), which this call, in AppDelegate's init, paid on the main thread
        // before the Dock stops bouncing (CMUX-631).
        return Task.detached(priority: .userInitiated) {
            mark("settings_read.started")
            let file = CmuxConfigFile.launchFile()
            mark("settings_read.file")
            let reader = ManagedPreferenceLocation.defaultReader()
            mark("settings_read.managed_reader")
            let read = launchRead(file: file, managedReader: reader, buildDefaults: buildDefaults, valid: valid, mark: mark)
            mark("settings_read.done")
            return read
        }
    }

    /// The launch read's process side, on the main thread before the first window: the font smoothing
    /// default (see ``readAtLaunch(file:buildDefaults:)``).
    public static func appliedAtLaunch(_ read: LaunchRead) -> LaunchRead {
        ProcessFontSmoothing.apply(read.snapshot.fontSmoothing, to: .standard)
        return read
    }

    /// ``readAtLaunch(file:buildDefaults:)`` without its process side, on any thread.
    private nonisolated static func launchRead(file: CmuxConfigFile.LaunchFile, managedReader: any ManagedPreferenceReader,
                                               buildDefaults: SettingsBuildDefaults,
                                               valid: (densities: Set<String>, metrics: Set<String>),
                                               mark: (String) -> Void = { _ in }) -> LaunchRead {
        var read = readAtLaunch(fileURL: file.url, managedReader: managedReader, buildDefaults: buildDefaults, valid: valid, mark: mark)
        read.createdEmptyFile = file.createdEmpty
        read.appliesFontSmoothing = true
        return read
    }

    public static func readAtLaunch(
        fileURL: URL, managedReader: any ManagedPreferenceReader = ManagedPreferenceLocation.defaultReader(),
        buildDefaults: SettingsBuildDefaults = .none
    ) -> LaunchRead {
        readAtLaunch(fileURL: fileURL, managedReader: managedReader, buildDefaults: buildDefaults, valid: validValues)
    }

    private nonisolated static func readAtLaunch(fileURL: URL, managedReader: any ManagedPreferenceReader, buildDefaults: SettingsBuildDefaults,
                                                 valid: (densities: Set<String>, metrics: Set<String>),
                                                 mark: (String) -> Void = { _ in }) -> LaunchRead {
        let source = Result { try CmuxConfigFile.source(at: fileURL) }
        mark("settings_read.source")
        let managed = managedReader.read()
        mark("settings_read.managed")
        return LaunchRead(loaded: loaded(source, managed: managed, team: .none, lastGood: .object([:]), valid: valid,
                                         configDirectory: fileURL.deletingLastPathComponent(), buildDefaults: buildDefaults,
                                         listingThemes: false, mark: mark),
                          fileURL: fileURL, buildDefaults: buildDefaults)
    }

    fileprivate typealias Loaded = (inputs: SettingsLoadInputs, effective: EffectiveSettings, snapshot: CmuxConfigSnapshot,
                                    themes: ThemeFilesRead)
    private static var validValues: (densities: Set<String>, metrics: Set<String>) {
        (SettingsApplier.validDensities, SettingsApplier.validMetrics)
    }

    /// Parses the file's text and merges the managed layers.
    private nonisolated static func loaded(_ read: Result<String, any Error>, managed: ManagedPreferences, team: TeamPolicyLayer,
                                           lastGood: JSONValue, valid: (densities: Set<String>, metrics: Set<String>),
                                           configDirectory: URL, buildDefaults: SettingsBuildDefaults,
                                           lastGoodTheme: SettingsLoadInputs.ThemeFile? = nil, listingThemes: Bool = true,
                                           sidebarLooksFolder: URL? = SidebarLookPreset.bundledFolder,
                                           mark: (String) -> Void = { _ in }) -> Loaded {
        var source = ""
        var problem: String?
        var root = lastGood
        do {
            source = try read.get()
            let parsed = try JSONC.parse(source)
            if case .object = parsed { root = parsed } else { problem = "root is not an object" }
        } catch {
            problem = JSONC.problem(error, in: source)
        }
        mark("settings_read.parsed")
        // Managed layers always merge, over the last good file when this one
        // is unreadable, so MDM forced values apply even while the user's
        // file is broken (spec/enterprise.md 5.2).
        var effective = EffectiveSettings.merge(file: root, managed: managed, team: team)
        effective.root = buildDefaults.filling(effective.root)
        mark("settings_read.merged")
        // The theme file applies over the user's file and under managed values (ThemeFileOverlay).
        let themes = ThemeFilesRead(effective.root, configDirectory: configDirectory, managed: Set(effective.managedKeys.keys),
                                    lastGood: lastGoodTheme, listing: listingThemes)
        effective.root = themes.applied
        mark("settings_read.themes")
        // The sidebar look fills only what every layer above leaves unset (SidebarLookPreset).
        let look = SidebarLookPreset.applying(to: effective.root, folder: sidebarLooksFolder)
        effective.root = look.root
        mark("settings_read.sidebar_look")
        var snapshot = CmuxConfigSnapshot.parse(
            effective.root, validDensities: valid.densities, validMetrics: valid.metrics, configDirectory: configDirectory
        )
        mark("settings_read.snapshot")
        snapshot.themeDensity = themes.density
        if let problem { snapshot.diagnostics.insert(SettingsDiagnostic(kind: .unreadableFile, path: "", message: problem), at: 0) }
        snapshot.diagnostics += effective.diagnostics + themes.diagnostics
        var inputs = SettingsLoadInputs(source: source, managed: managed, team: team, sidebarLookGroupBackground: look.groupBackground)
        inputs.themeFile = themes.overlay.map { SettingsLoadInputs.ThemeFile(name: $0.name, source: themes.activeSource) }
        return (inputs, effective, snapshot, themes)
    }

    private func adopt(_ loaded: Loaded) {
        loadHooks.forEach { $0() }
        if themeFileSources != loaded.themes.sources {
            themeFileSources = loaded.themes.sources
            appliedCount += 1
        }
        if let name = loaded.themes.overlay?.name, let good = loaded.themes.goodSource { lastGoodThemeFile = SettingsLoadInputs.ThemeFile(name: name, source: good) }
        passThemeSlots(loaded.themes.overlay.map { SettingsLoadInputs.ThemeFile(name: $0.name, source: loaded.themes.goodSource) })
        if loaded.inputs != lastSource || loadCount == 0 {
            lastSource = loaded.inputs
            appliedCount += 1
            // A file change ends a preview: the loaded values apply.
            previewingKey = nil
            previewSnapshot = nil
            // The look's own font files first, so the families it names resolve as it applies.
            themeFonts.use(loaded.themes.overlay?.fontFiles ?? [])
            diagnostics = applier.apply(loaded.snapshot)
            // For the next launch: AppKit keeps this launch's text weight (ProcessFontSmoothing).
            // The chrome text cmux draws itself (the sidebar, tabs) takes the new weight now, as
            // web pages do (https://github.com/manaflow-ai/cmux/issues/44844).
            if appliesFontSmoothing {
                ProcessFontSmoothing.applyLive(loaded.snapshot.fontSmoothing)
            }
            let effective = loaded.effective
            snapshot = loaded.snapshot
            themeFile = loaded.themes.overlay
            rootUnderThemeFile = loaded.themes.base
            if watcher != nil, themeWatchers?.name != loaded.themes.overlay?.name { watchThemeFiles(named: loaded.themes.overlay?.name) }
            fileRoot = effective.fileRoot
            managedKeys = effective.managedKeys
            managedChatRoots = effective.managedChatRoots
            managedPolicy = effective.policy
            let policy = ManagedPreferences.disabledFeatures(in: effective.policy, root: effective.root)
            applier.registry.disabledFeatures = policy.features
            if let problem = policy.problem { diagnostics.append(problem) }
            // Settings > Menus: the person's right-click menu arrangements (ContextMenusSetting).
            var menuProblems: [SettingsDiagnostic] = []
            let menus = ContextMenusSetting.parse(effective.root, diagnostics: &menuProblems)
            applier.registry.contextMenuLayouts = menus.layouts
            applier.registry.showsCustomizeMenuItem = menus.showsCustomizeItem
            diagnostics += menuProblems
            file.managedGuard.update(effective.managedKeys)
            reportManagedStatus(managed: loaded.inputs.managed, team: loaded.inputs.team, effective: effective)
        }
        loadCount += 1
        let ready = loadWaiters.filter { $0.count <= loadCount }
        loadWaiters.removeAll { $0.count <= loadCount }
        ready.forEach { $0.continuation.resume() }
    }
}

extension SettingsController {
    /// The theme files one load read: every file in the folder, and the active one applied.
    fileprivate nonisolated struct ThemeFilesRead: Sendable {
        /// The root under the theme file.
        let base: JSONValue
        /// The root with the theme file applied.
        let applied: JSONValue
        let overlay: ThemeFileOverlay?
        /// The file's own density, unless a managed layer or the person's own density row (an exception) holds it.
        let density: DensityTokens?
        let activeSource: String?
        /// The text the applied overlay was read from: the active file's, or its last good text while
        /// the file does not parse. Nil when no file applies.
        let goodSource: String?
        let sources: [String: String]
        /// The overlay's, a name that is no theme file name, and a note at each key the file sets.
        let diagnostics: [SettingsDiagnostic]
        /// At most this many files are read for the list; the active one always is.
        static let listLimit = 200

        /// Reads the active theme file and, `listing`, every file in the folder (for the palette and
        /// previews). File I/O: off the main thread, except the launch read, which reads only the
        /// active file (as it reads cmux-next.json) so the first window draws in its look.
        init(_ root: JSONValue, configDirectory: URL, managed: Set<String>, lastGood: SettingsLoadInputs.ThemeFile?, listing: Bool) {
            base = root
            var sources: [String: String] = [:]
            if listing {
                for name in ThemeFileSetting.names(configDirectory: configDirectory).prefix(Self.listLimit) {
                    if let text = try? ThemeFileOverlay.source(named: name, configDirectory: configDirectory)?.get() { sources[name] = text }
                }
            }
            self.sources = sources
            let settingPath = ThemeFileSetting.configPath.joined(separator: ".")
            guard let name = ThemeFileSetting.name(in: root) else {
                overlay = nil
                density = nil
                activeSource = nil
                goodSource = nil
                applied = root
                diagnostics = root.value(at: ThemeFileSetting.configPath).map { _ in
                    [SettingsDiagnostic(kind: .invalidValue, path: settingPath,
                                        message: "expected a theme file name, such as \"tokyo\" for themes/tokyo.json")]
                } ?? []
                return
            }
            let source = sources[name].map { Result<String, any Error>.success($0) }
                ?? ThemeFileOverlay.source(named: name, configDirectory: configDirectory)
            let folder = ThemeFileSetting.folder(configDirectory: configDirectory)
            var overlay = ThemeFileOverlay(name: name, source: source, base: root, folder: folder)
            activeSource = try? source?.get()
            var good = overlay.isLoaded ? activeSource : nil
            // A save that does not parse keeps the file's last good text, with the problem noted.
            if overlay.isUnparsable, let lastGood, lastGood.name == name, let text = lastGood.source {
                let problems = overlay.diagnostics
                overlay = ThemeFileOverlay(name: name, source: .success(text), base: root, folder: folder)
                overlay.diagnostics += problems
                good = text
            }
            goodSource = good
            self.overlay = overlay
            // The keys the person changed over the file keep their own value (#44894).
            let exceptions = ThemeFileExceptionsSetting.keys(in: root)
            applied = overlay.applied(to: root, managed: managed.union(exceptions))
            // Each row the file sets says where its value comes from.
            let file = "\(ThemeFileSetting.folderName)/\(name).\(ThemeFileSetting.fileExtension)"
            // The file's own density is over both density rows, unless the person changed one over the file.
            density = overlay.density(under: managed.union(exceptions))
            let densityRows = density == nil ? [] : [DensitySetting.configPath, CustomDensitySelectionSetting.configPath]
                .filter { path in !overlay.values.contains { $0.path == path } }.map { $0.joined(separator: ".") }
            diagnostics = overlay.diagnostics + (overlay.values.map { $0.path.joined(separator: ".") } + densityRows)
                .filter { id in !managed.contains { $0 == id || id.hasPrefix($0 + ".") || $0.hasPrefix(id + ".") } }
                .map { id in
                    exceptions.contains(id)
                        ? SettingsDiagnostic(kind: .overThemeFile, path: id,
                                             message: "your value applies over the theme file's; Reset returns to the file's", file: file)
                        : SettingsDiagnostic(kind: .setByThemeFile, path: id,
                                             message: "set by the theme file; a change here applies over it", file: file)
                }
        }
    }

    /// Hands the active theme file's text (nil: none) to ``resolveThemeSlots`` and its answer to
    /// `DesignSettings.themeSlots` as is; the daemon reads and checks the slots.
    fileprivate func passThemeSlots(_ input: SettingsLoadInputs.ThemeFile?) {
        guard let resolve = resolveThemeSlots else { return }
        if let asked = themeSlotsAsked, asked.input == input { return }
        themeSlotsAsked?.task?.cancel()
        let design = applier.design
        guard let input, let text = input.source else {
            themeSlotsAsked = (input, nil)
            design.themeSlots = [:]
            return
        }
        themeSlotsAsked = (input, Task { @MainActor [reloadTimeline] in
            let slots = await resolve(input.name, text)
            if !Task.isCancelled { design.themeSlots = slots; reloadTimeline.mark(.slots) }
        })
    }
}
