import AppKit
import CmuxNextActions
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPages
import CmuxNextServer
import CmuxNextSettings
import CmuxNextTerminal
import Foundation
import Observation

/// Serves the React Settings page's `cmux.settings/1` ops (webviews/src/pages/settings/ops.ts)
/// from the app's `SettingsController`: the same validated writer, file watcher and managed-key
/// guard as every other settings writer (palette, CLI `settings.set`).
///
/// INTERIM OWNER (R82): the daemon serves no `settings.*` v2 ops yet. When its config actor
/// does, `PageFactory.settingsPage` routes `cmux.settings.` to `DaemonPageRelay` and this type
/// goes; the page does not change, because the shapes and codes here are the daemon's.
@MainActor
final class SettingsPageProvider: PageProvider {
    private let settings: SettingsController
    /// Value domains the page offers in menus (`themes`, `font_families`, `sounds`, `recent_fonts`).
    private let domains: @MainActor () -> [String: [String]]
    /// Live lists Settings shows beside the schema rows (spaces, machines, browser profiles), by
    /// section (``SettingsHostSection``); nil in tests without an app.
    private let hostSections: [SettingsHostSection]?
    /// The Accounts part of the page (R82 commit 3): its state, and one gesture; nil in tests
    /// without an app.
    var accountsState: (@MainActor () -> JSONValue)?
    var loadSignInAccounts: (@MainActor () async -> Void)?
    var accountsRun: (@MainActor (JSONValue) async throws -> JSONValue)?
    /// Settings > Agents (BRING-YOUR-OWN-HARNESS): the harness list and its gestures; nil in tests
    /// without an app.
    var agents: AgentHarnessCenter?
    /// Settings > Agents > Harnesses (cx-mg91, `SettingsHarnesses`): its state, and one gesture;
    /// nil in tests without an app.
    var harnessesState: (@MainActor () -> JSONValue)?
    /// Settings > Extensions > Helper Apps: the helpers' badges, observed (`cmux.settings.helpers.changed`: the card
    /// reads its list again when a count changes); nil in tests without an app.
    var helperBadges: (@MainActor () -> JSONValue)?
    var harnessesRun: (@MainActor (JSONValue, PageCallContext?) async throws -> JSONValue)?
    /// Settings > Devices (the device hub): async state read, off-main snapshot watch, and gesture; nil in tests.
    var devicesState: (@MainActor () async -> JSONValue)?
    var devicesWatch: (@MainActor (@escaping @MainActor (JSONValue) -> Void) -> PageSubscription)?
    /// Settings > Accounts > Cloud Environments (``CloudEnvironmentsSettings``).
    var environments: CloudEnvironmentsSettings?
    var allotment: CloudAllotmentPage?, cloudPlan: (@MainActor () -> JSONValue)?
    var devicesRun: (@MainActor (JSONValue) async throws -> JSONValue)?
    /// Settings > Privacy > Shared Links (``SettingsSharedLinks``): this Mac's chat shares, and Revoke.
    var sharesList: (@MainActor () async throws -> JSONValue)?
    var sharesRevoke: (@MainActor (String) async throws -> JSONValue)?
    /// Settings > Keys (CmuxNextKeys `SettingsKeys`): its `cmux.settings.keys.*` ops and stream; nil in tests without an app.
    var keys: (any PageProvider)?
    var devicesWatching: (@MainActor (Bool) -> Void)?
    /// Settings > Models (`SettingsModels`, cmux-tui/docs/model-connections.md); nil in tests without an app.
    var models: (any PageProvider)?
    /// Parts another package serves whole, by op (Agent integrations, try on, Customization Library); empty in tests without an app.
    var parts: [String: any PageProvider] = [:]
    /// The theme picker's write (level, spec or nil) and its spec check (R82 commit 4).
    var setTheme: (@MainActor (_ level: String, _ spec: String?) throws -> Void)?
    var acceptsTheme: (@MainActor (String) -> Bool)?
    /// Every published theme's colors (`cmux.settings.theme.colors`), for the Theme section's
    /// preview and swatches; nil in tests without an app.
    var themeColors: (@MainActor () -> [ThemeFileColors])?
    /// A folders-only NSOpenPanel returning absolute paths; injectable without opening UI in tests.
    var pickChatFolders: @MainActor () async -> [String]? = { await ChatRootPicker().choose() }
    /// The cmux picker for folders (R89): the paths the person chose (`~/` for home), nil when
    /// they left it.
    var pickFolders: (@MainActor () async -> [String]?)?
    /// Save as Ghostty Theme and Import Theme File (`cmux.settings.theme.save`/`.import`).
    var themeFiles: SettingsThemeFiles?
    /// The colors the Ghostty config sets itself, which no theme changes (the host lists'
    /// `theme_overrides`), and the reload after Let Themes Set Colors turned them off; nil in
    /// tests without an app.
    var themeOverrides: (@MainActor () -> [GhosttyColorOverride])?
    var reloadGhosttyConfig: @MainActor () -> Void = { GhosttyRuntime.shared.reloadConfig() }
    /// Open Ghostty Config: the file of the first override in cmux's editor at its line; false when
    /// it did not open (Finder then shows the file).
    var openThemeOverride: (@MainActor (GhosttyColorOverride) -> Bool)?
    var openThemeFile: SettingsThemeFileOpener? // Open Theme File; nil in tests without an app.
    /// The backgrounds folder and its image picker (`cmux.settings.backdrop.choose_image`).
    var backdropImages: SettingsBackdropImages?
    /// Browse more art: the museum search's results for this page.
    var museumArt: MuseumArtSession?
    var workspaceBackgrounds: SettingsWorkspaceBackgrounds?
    /// The registry's buttons for a section (`SettingsSchema.actions(in:)`): id, localized title,
    /// and whether it can run now.
    var sectionActions: (@MainActor (SettingsSection) -> JSONValue)?
    /// Settings > Devices' Remove (plans/cmux-next/add-device-DESIGN.md 2.5): the error to show, or nil.
    var removeDevice: (@MainActor (String) async -> String?)?
    /// Settings > Devices' Full access switch on a paired client machine: the error to show, or nil.
    var setDeviceFullAccess: (@MainActor (String, Bool) async -> String?)?
    /// Settings > Devices' Screen sharing or Control switch of this joined Mac (`screen`, `control`): the error to show, or nil.
    var setJoinConsent: (@MainActor (String, Bool) async -> String?)?
    /// Whether the gesture at this uptime was the person's own input from the HID system
    /// (``PersonInputLedger/backs(_:)``); nil, never.
    var personBacksGesture: (@MainActor (TimeInterval) -> Bool)?
    /// Settings > Machines' "Dedicated agent machine" switch on a Cloud machine: the error to show, or nil.
    var setMachineVmHost: (@MainActor (String, Bool) async -> String?)?
    /// Notification sounds: the ▷ preview and Custom Sound…; nil in tests without an app.
    var sounds: NotificationSoundImport?
    /// Touch ID or the password, which every turn-on of Full access or Dedicated agent machine needs; nil, never.
    var ownerConfirm: (any DeviceOwnerAuthenticating)?
    let wideningGate: PageWideningGate
    /// Results of recent writes by idempotency key (a retried key replays its first answer).
    private var replies: [(key: String, value: JSONValue)] = []
    private static let replayLimit = 64
    /// Let Themes Set Colors' rounds: a file and the includes before it that set the same color.
    private static let overrideRounds = 4

    init(settings: SettingsController, domains: @escaping @MainActor () -> [String: [String]] = { [:] },
         hostSections: [SettingsHostSection]? = nil, wideningGate: PageWideningGate = PageWideningGate()) {
        self.settings = settings
        self.domains = domains
        self.hostSections = hostSections
        self.wideningGate = wideningGate
    }

    /// A theme's colors as the page reads them (`GhosttyTheme` in webviews/src/theme/ghosttyTheme.ts).
    static func json(_ colors: ThemeFileColors) -> JSONValue {
        var object: [String: JSONValue] = [
            "name": .string(colors.name),
            "background": .string(AppTheme.hex(colors.background)),
            "foreground": .string(AppTheme.hex(colors.foreground)),
            "palette": .array(colors.palette.map { $0.map { .string(AppTheme.hex($0)) } ?? .null }),
        ]
        for (key, color) in [("selectionBackground", colors.selectionBackground), ("selectionForeground", colors.selectionForeground),
                             ("cursorColor", colors.cursorColor), ("cursorText", colors.cursorText), ("accent", colors.accent)] {
            if let color { object[key] = .string(AppTheme.hex(color)) }
        }
        return .object(object)
    }

    /// SECURITY: Full access and Dedicated agent machine turn on only with the person's own click or key in
    /// this page, spent once, then Touch ID or the password (``PageWideningGate``); an off takes any input.
    func widen(_ key: String, _ id: String, reason: String, on: Bool, _ context: PageCallContext,
               _ write: @escaping @MainActor (String, Bool) async -> String?) async throws -> String? {
        if on { try requirePersonsGesture(context) }
        let confirm: (@MainActor () async -> Bool)?
        if let owner = ownerConfirm {
            let confirmReason = reason
            confirm = { @MainActor in await owner.authenticate(reason: confirmReason) }
        } else {
            confirm = nil
        }
        return try await wideningGate.set("\(key) \(id)", on: on, confirm: confirm, refusal: Self.personOnly) { on, _ in
            return await write(id, on)
        }
    }

    func requirePersonsGesture(_ c: PageCallContext) throws { guard c.page == PageDescriptor.settings.id, c.userGesture, let event = c.gestureEvent, personBacksGesture?(event) == true, wideningGate.claimGesture(event) else { throw Self.personOnly } } // The person's own HID-backed click or key here, spent once.

    /// A host the App wires in (nil in tests without an app), or the page's `cmux.page.unavailable`.
    private static func host<Host>(_ host: Host?, _ name: String) throws -> Host {
        guard let host else { throw PageError(code: "cmux.page.unavailable", message: "no \(name)") }
        return host
    }

    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        if let part = parts[op] { return try await part.call(op, params: params, context: context) }
        switch op {
        case "cmux.settings.list": return list(section: params["section"]?.stringValue)
        case "cmux.settings.snapshot": return snapshot()
        case "cmux.settings.set":
            guard let value = params["value"] else { throw PageError.invalidParams("value is required") }
            let descriptor = try descriptor(params)
            try requirePerson(context, for: descriptor)
            return try await mutation(params) { try await self.write(descriptor, value == .null ? nil : value, by: Self.writer(context)); self.sounds?.wrote(descriptor.id, self.settings.snapshot.notifications); return [descriptor.id] }
        case "cmux.settings.reset":
            let descriptor = try descriptor(params)
            try requirePerson(context, for: descriptor)
            return try await mutation(params) { try await self.write(descriptor, nil, by: Self.writer(context)); self.sounds?.wrote(descriptor.id, self.settings.snapshot.notifications); return [descriptor.id] }
        case "cmux.settings.reset_all":
            try requirePerson(context) // Reset All rewrites computerUse.* too
            return try await mutation(params) {
                let before = self.settings.snapshot.root
                do {
                    try await self.settings.resetAllSettings(by: Self.writer(context))
                } catch let userOnly as SettingUserOnly {
                    throw PageError.userOnly(userOnly)
                }
                await self.settings.reload()
                return SettingsSchema.all.filter { $0.storedValue(in: before) != $0.storedValue(in: self.settings.snapshot.root) }.map(\.id)
            }
        case "cmux.settings.host.lists": return SettingsHostSection.merged(try Self.host(hostSections, "host lists").map { $0.read() })
        case "cmux.settings.devices.remove":
            guard let id = params["id"]?.stringValue else { throw PageError.invalidParams("id is required") }
            return try await Self.host(removeDevice, "devices")(id).map { ["error": .string($0)] } ?? .object([:])
        case "cmux.settings.devices.full_access":
            guard let id = params["id"]?.stringValue, let on = params["on"]?.boolValue else {
                throw PageError.invalidParams("id and on are required")
            }
            // SECURITY: on lets that machine's chats edit files and run commands here without asking (``widen``).
            let reason = RemoteStrings.fullAccessConfirmReason
            return try await widen("fullAccess", id, reason: reason, on: on, context, Self.host(setDeviceFullAccess, "devices")).map { ["error": .string($0)] } ?? .object([:])
        case "cmux.settings.devices.join_consent":
            guard let surface = params["surface"]?.stringValue, JoinConsentSurface(rawValue: surface) != nil,
                  let on = params["on"]?.boolValue else {
                throw PageError.invalidParams("surface (screen, control or signedInMachines) and on are required")
            }
            // SECURITY: turning one on lets the team's other machines (or the person's other Macs) see or control this Mac, so,
            // like Full access, only the person's own click or key in this page turns it on (spent
            // once), and acpmux then takes it only over a line proven as the person. Stricter than
            // Full access: the gesture must be the HID system's input (``PersonInputLedger``), so an
            // agent with Control consent driving this page (the cmux-cua helper posts real-looking
            // clicks) never grants itself more, and the app's line to acpmux is the person's anyway.
            // Off only narrows, so it needs no gesture and takes any input.
            if on { try JoinConsentModel.requirePersonGesture(context, page: PageDescriptor.settings.id, backs: personBacksGesture,
                                                              claim: wideningGate.claimGesture) }
            let write = try Self.host(setJoinConsent, "devices")
            return try await wideningGate.setWithoutConfirmation(
                "joinConsent \(surface)", on: on,
                refusal: Self.personOnly
            ) { value in await write(surface, value) }.map { ["error": .string($0)] } ?? .object([:])
        case "cmux.settings.machines.vm_host":
            guard let id = params["id"]?.stringValue, let on = params["on"]?.boolValue else {
                throw PageError.invalidParams("id and on are required")
            }
            // On lets that machine take the VM boundary again (its remote chains run without the sandbox): ``widen``.
            let reason = RemoteStrings.vmHostConfirmReason
            return try await widen("vmHost", id, reason: reason, on: on, context, Self.host(setMachineVmHost, "machines")).map { ["error": .string($0)] } ?? .object([:])
        case "cmux.settings.accounts.state": await loadSignInAccounts?(); return try Self.host(accountsState, "accounts")()
        case "cmux.settings.accounts.run": return try await Self.host(accountsRun, "accounts")(params)
        case "cmux.settings.agents.state": return try Self.host(agents, "agents").pageState
        case "cmux.settings.agents.run": return try await Self.host(agents, "agents").runPage(params)
        case "cmux.settings.harnesses.state": return try Self.host(harnessesState, "harnesses")()
        case "cmux.settings.harnesses.run": return try await Self.host(harnessesRun, "harnesses")(params, context)
        case "cmux.settings.models.state", "cmux.settings.models.run": return try await Self.host(models, "models").call(op, params: params, context: context)
        case "cmux.settings.environments.state": return try await Self.host(environments, "environments").pageState()
        case "cmux.settings.environments.run": return try await Self.host(environments, "environments").runPage(params)
        case "cmux.settings.cloud.allotment.get": return try await Self.host(allotment, "allotment").read()
        case "cmux.settings.cloud.plan.get": return try Self.host(cloudPlan, "cloud plan")()
        case "cmux.settings.devices.state": return try await Self.host(devicesState, "devices")()
        case "cmux.settings.shares.list": return try await Self.host(sharesList, "shares")()
        case "cmux.settings.shares.revoke":
            guard let id = params["share_id"]?.stringValue, !id.isEmpty else { throw PageError.invalidParams("share_id") }
            return try await Self.host(sharesRevoke, "shares")(id)
        case "cmux.settings.devices.run": // SECURITY: agents-may-share on (no dialog for agents): the person's own click only.
            if params["action"]?.stringValue == "setAgentsMayShare", params["on"]?.boolValue == true { try requirePersonsGesture(context) }
            return try await Self.host(devicesRun, "devices")(params)
        case "cmux.settings.keys.list", "cmux.settings.keys.answer", "cmux.settings.keys.decline", "cmux.settings.keys.revoke":
            return try await Self.host(keys, "keys").call(op, params: params, context: context)
        case "cmux.settings.theme.set":
            guard let setTheme else { throw PageError(code: "cmux.page.unavailable", message: "no theme host") }
            guard let level = params["level"]?.stringValue else { throw PageError.invalidParams("level is required") }
            do { try setTheme(level, params["spec"]?.stringValue) } catch { throw PageError.invalidParams("unknown theme level \(level)") }
            return .object([:])
        case "cmux.settings.theme.colors": return try ["themes": .array(Self.host(themeColors, "theme colors")().map(Self.json))]
        case "cmux.settings.theme.save", "cmux.settings.theme.import":
            guard let themeFiles else { throw PageError(code: "cmux.page.unavailable", message: "no theme files") }
            return try await themeFiles.call(op, params: params, edits: settings.applied.themeEdits, writer: Self.writer(context))
        case "cmux.settings.theme.overrides.release":
            // Let Themes Set Colors: comments out the lines in the person's Ghostty files. The host
            // names the lines from the applied config; the page names no file.
            guard Self.writer(context) == .user else { throw Self.personOnly }
            let current = try Self.host(themeOverrides, "theme overrides")
            // An earlier file (an include) can set the same color: after a reload it is the one in
            // effect, so turn that off too, a bounded number of rounds.
            var changed = Set<URL>()
            for _ in 0..<Self.overrideRounds {
                let overrides = current()
                guard !overrides.isEmpty else { break }
                do {
                    let files = try await Task.detached(priority: .userInitiated) { try GhosttyColorOverride.turnOff(overrides) }.value
                    guard !files.isEmpty else { break }
                    changed.formUnion(files)
                } catch {
                    throw PageError.failed(error, code: "cmux.settings.theme.overrides_failed")
                }
                reloadGhosttyConfig()
            }
            return ["files": .number(Double(changed.count))]
        case "cmux.settings.theme.overrides.open":
            guard Self.writer(context) == .user else { throw Self.personOnly }
            guard let first = try Self.host(themeOverrides, "theme overrides")().first else { return .object([:]) }
            if openThemeOverride?(first) != true { NSWorkspace.shared.revealInBackground([URL(fileURLWithPath: first.file)]) }
            return .object([:])
        case "cmux.settings.theme.file.open":
            guard Self.writer(context) == .user else { throw Self.personOnly }
            return try await Self.host(openThemeFile, "theme file").open()
        case "cmux.settings.theme.accepts":
            return ["accepts": .bool(acceptsTheme?(params["text"]?.stringValue ?? "") ?? false)]
        case "cmux.settings.folders.add":
            // A folder list row's Add (picker.pinned, files.roots): the person chooses in the
            // native cmux picker, so the write is theirs even for a user-only key.
            let descriptor = try descriptor(params)
            guard descriptor.kind == .folderList else { throw PageError.invalidParams("\(descriptor.id) is not a folder list") }
            if descriptor.path == ChatSettings.rootsPath, Self.writer(context) != .user {
                throw PageError.userOnly(SettingUserOnly(key: descriptor.id, writer: Self.writer(context)))
            }
            let picker = descriptor.path == ChatSettings.rootsPath ? pickChatFolders : pickFolders
            guard let picker else { throw PageError(code: "cmux.page.unavailable", message: "no folder picker") }
            guard let chosen = await picker(), !chosen.isEmpty else { return ["added": []] }
            let source = descriptor.path == ChatSettings.rootsPath ? settings.fileRoot : settings.snapshot.root
            let current = (descriptor.storedValue(in: source)?.arrayValue ?? []).compactMap(\.stringValue)
            let added = chosen.filter { !current.contains($0) }
            if !added.isEmpty {
                // concurrency-allow: the settings owner writes through its CmuxConfigFile actor, off the main actor
                try await write(descriptor, .array((current + added).map(JSONValue.string)), by: .user)
            }
            return ["added": .array(added.map(JSONValue.string))]
        case "cmux.settings.backdrop.choose_image":
            return try await chooseBackdropImage()
        case "cmux.settings.backdrop.wallpaper_settings":
            AppleWallpapers.settingsURL.map { NSWorkspace.shared.openInBackground($0) }
            return .object([:])
        case "cmux.settings.art.search", "cmux.settings.art.use":
            return try await museumArt(op, params: params)
        case "cmux.settings.backdrop.workspace", "cmux.settings.backdrop.workspace.set", "cmux.settings.backdrop.workspace.preview":
            return try workspaceBackground(op, params: params, context: context)
        case "cmux.settings.section.actions":
            guard let name = params["section"]?.stringValue, let section = SettingsSection(rawValue: name) else {
                throw PageError.invalidParams("section is required")
            }
            return sectionActions?(section) ?? .array([])
        case "cmux.settings.file.reveal":
            NSWorkspace.shared.revealInBackground([settings.file.url])
            return .object([:])
        case "cmux.settings.preview":
            // Live preview (R82 commit 5): the value applies to every window without a write;
            // the gesture's end writes it with cmux.settings.set, or preview.end restores. `also`
            // ([{key, value}]) previews more keys with it as one preview (the whole-app theme preview).
            let edits = try ([params] + (params["also"]?.arrayValue ?? [])).map { edit -> (SettingDescriptor, JSONValue?) in
                let descriptor = try descriptor(edit)
                try requirePerson(context, for: descriptor)
                if let source = settings.managedSource(for: descriptor) {
                    throw PageError(code: "cmux.settings.managed", message: "\(descriptor.id) is managed", details: source.pageInfo)
                }
                guard Self.writer(context).mayWrite(descriptor) else {
                    throw PageError.userOnly(SettingUserOnly(key: descriptor.id, writer: Self.writer(context)))
                }
                return (descriptor, edit["value"].flatMap { $0 == .null ? nil : $0 })
            }
            guard settings.preview(edits) else {
                throw PageError(code: "cmux.settings.invalid", message: "\(edits.map(\.0.id).joined(separator: ", ")) does not accept this value")
            }
            return ["previewing": .string(edits[0].0.id)]
        case "cmux.settings.preview.end":
            settings.endPreview()
            return .object([:])
        case "cmux.settings.sound.play":
            guard let name = params["name"]?.stringValue else { throw PageError.invalidParams("name is required") }
            try Self.host(sounds, "sounds").preview(name)
            return .object([:])
        case "cmux.settings.sound.import": // Custom Sound…: the person picks the file in the open panel, so the write is theirs.
            let descriptor = try descriptor(params)
            guard descriptor.kind == .sound else { throw PageError.invalidParams("\(descriptor.id) is not a sound") }
            let picked: String?
            do { picked = try await Self.host(sounds, "sounds").pick() } catch let failure as ActionWorkFailure { throw PageError(code: "cmux.settings.sound.import", message: failure.message) }
            guard let name = picked else { return ["name": .null] }
            try await write(descriptor, .string(name), by: Self.writer(context)) // concurrency-allow: the settings owner writes through its CmuxConfigFile actor, off the main actor
            return ["name": .string(name)]
        default:
            throw PageError.unknownOp(op)
        }
    }

    /// `cmux.settings.changed`: one event per load that changed schema keys (any writer: this
    /// page, the palette, the CLI or a hand edit of the file).
    func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        if stream == "cmux.settings.accounts.changed", let accountsState { return Self.watch(accountsState, onEvent: onEvent) }
        if stream == "cmux.settings.agents.changed", let agents {
            agents.beginWatching()
            let watch = Self.watch({ agents.pageState }, onEvent: onEvent)
            return PageSubscription { watch.cancel(); Task { @MainActor in agents.endWatching() } }
        }
        if stream == "cmux.settings.devices.changed", let devicesWatch {
            devicesWatching?(true)
            let watch = devicesWatch(onEvent), watching = devicesWatching
            return PageSubscription { watch.cancel(); Task { @MainActor in watching?(false) } }
        }
        if stream == "cmux.settings.keys.changed", let keys { return try await keys.subscribe(stream, filter: filter, context: context, onEvent: onEvent) }
        if stream == "cmux.settings.harnesses.changed", let harnessesState { return Self.watch(harnessesState, onEvent: onEvent) }
        if stream == "cmux.settings.helpers.changed", let helperBadges { return Self.watch(helperBadges, onEvent: onEvent) }
        if stream == "cmux.settings.models.changed", let models { return try await models.subscribe(stream, filter: filter, context: context, onEvent: onEvent) }
        if stream == "cmux.settings.host.changed", let hostSections { return SettingsHostSection.watch(hostSections, onEvent: onEvent) }
        guard stream == "cmux.settings.changed" else { throw PageError.unknownOp(stream) }
        let settings = settings
        // Capture before returning the subscription so an immediate mutation cannot become
        // the task's baseline and disappear from the first event.
        let initialRoot = settings.snapshot.root
        let initialFileRoots = settings.fileRoot.value(at: ChatSettings.rootsPath)
        let initialManagedRoots = settings.managedChatRoots
        let task = Task { @MainActor in
            var last = initialRoot
            var lastFileRoots = initialFileRoots
            var lastManagedRoots = initialManagedRoots
            for await (count, root, fileRoots, managedRoots) in ObservationStream({
                (settings.loadCount, settings.snapshot.root, settings.fileRoot.value(at: ChatSettings.rootsPath), settings.managedChatRoots)
            }) {
                let keys = SettingsSchema.all.filter {
                    $0.storedValue(in: root) != $0.storedValue(in: last)
                        || ($0.path == ChatSettings.rootsPath && (fileRoots != lastFileRoots || managedRoots != lastManagedRoots))
                }.map(\.id)
                lastFileRoots = fileRoots
                lastManagedRoots = managedRoots
                last = root
                if !keys.isEmpty { onEvent(["revision": .number(Double(count)), "keys": .array(keys.map(JSONValue.string))]) }
            }
        }
        return PageSubscription { task.cancel() }
    }

    /// One event per change of `read`'s value (the stores it reads are observable), carrying it; the baseline is read once (`current`).
    private static func watch(_ read: @escaping @MainActor () -> JSONValue,
                              onEvent: @escaping @MainActor (JSONValue) -> Void) -> PageSubscription {
        let task = Task { @MainActor in
            let (first, later) = ObservationStream.current { read() }
            var last = first
            for await value in later where value != last { last = value; onEvent(value) }
        }
        return PageSubscription { task.cancel() }
    }

    /// One event per change of an `Equatable & Sendable` snapshot, encoding to JSON off the main actor only when changed.
    static func watch<Snapshot: Equatable & Sendable>(
        _ read: @escaping @MainActor () -> Snapshot,
        encode: @escaping @Sendable (Snapshot) async -> JSONValue,
        onEvent: @escaping @MainActor (JSONValue) -> Void
    ) -> PageSubscription {
        let task = Task { @MainActor in
            let (first, later) = ObservationStream.current { read() }
            var last = first
            for await value in later where value != last {
                last = value
                let encoded = await encode(value)
                if !Task.isCancelled { onEvent(encoded) }
            }
        }
        return PageSubscription { task.cancel() }
    }

    // MARK: Reads

    private func list(section: String?) -> JSONValue {
        settings.pageRows(section: section, managedInfo: \.pageInfo)
    }

    private func snapshot() -> JSONValue {
        var managed: [String: JSONValue] = [:]
        for (key, source) in settings.managedKeys { managed[key] = source.pageInfo }
        var published: [String: JSONValue] = [:]
        for (name, values) in domains() { published[name] = .array(values.map(JSONValue.string)) }
        return [
            "revision": .number(Double(settings.loadCount)),
            // The page checks no hash yet; the daemon owner will send the export's.
            "schema_hash": "",
            "effective": settings.snapshot.root,
            "managed": .object(managed),
            "diagnostics": .array(settings.pageDiagnostics.map { ["path": .string($0.path), "message": .string($0.pageMessage)] }),
            "notes": settings.pageNotesWire,
            "domains": .object(published),
        ]
    }

    // MARK: Writes

    private func descriptor(_ params: JSONValue) throws -> SettingDescriptor {
        let key = params["key"]?.stringValue ?? ""
        let path = CmuxConfigFile.keyPath(from: key)
        if SettingsSchema.isRetired(path) { throw PageError(code: "cmux.settings.removed", message: "\(key) was removed") }
        guard let descriptor = SettingsSchema.descriptor(for: path) else {
            throw PageError(code: "cmux.settings.invalid", message: "\(key) is not a setting")
        }
        return descriptor
    }

    /// Runs one write and answers the v2 mutation result; a retried idempotency key replays.
    private func mutation(_ params: JSONValue, _ write: () async throws -> [String]) async throws -> JSONValue {
        let key = params["idempotency_key"]?.stringValue
        if let key, let reply = replies.first(where: { $0.key == key }) {
            guard case .object(var members) = reply.value else { return reply.value }
            members["replayed"] = .bool(true)
            return .object(members)
        }
        let keys = try await write()
        let value: JSONValue = ["value": ["keys": .array(keys.map(JSONValue.string))],
                                "revision": .string(String(settings.loadCount)), "replayed": false]
        if let key {
            replies.append((key, value))
            if replies.count > Self.replayLimit { replies.removeFirst() }
        }
        return value
    }

    /// SECURITY (agent_settable): a call from the bundled cmux.settings page (the router admits
    /// only its trusted frame) is the user's: any interaction with the page, a click, a key or an
    /// accessibility press (which reaches the page with no AppKit event, so `context.userGesture`
    /// cannot be required without locking out assistive technology). Posted GUI input cannot be
    /// told apart from a person's on macOS, so user-only keys are protected on the automation
    /// paths instead: the CLI, agents, scripts and the control socket's `settings.set` write as
    /// their origin and are refused. Any other page writes as a page.
    static func writer(_ context: PageCallContext) -> SettingWriter {
        context.page == PageDescriptor.settings.id ? .user : .caller("page")
    }

    /// The person's own click or key here backs `context`: for any row, or for a person-only `descriptor` (``ComputerUseSettings/isPersonOnly(_:)``).
    func requirePerson(_ context: PageCallContext, for descriptor: SettingDescriptor? = nil) throws {
        guard descriptor.map({ ComputerUseSettings.isPersonOnly($0.path) }) ?? true else { return }
        try context.requirePerson(on: PageDescriptor.settings.id, backs: personBacksGesture, refusal: Self.personOnly)
    }

    static var personOnly: PageError { PageError(code: PageNativeOp.userOnlyCode, message: RefusalStrings.personOnlyFromPage) } // an agent's person-only op

    func write(_ descriptor: SettingDescriptor, _ value: JSONValue?, by writer: SettingWriter) async throws {
        do {
            try await settings.setSetting(descriptor, to: value, by: writer)
        } catch let managed as SettingManaged {
            throw PageError(code: "cmux.settings.managed", message: String(describing: managed), details: managed.source.pageInfo)
        } catch let refused as SettingRefused {
            let reasons = descriptor.path == ChatSettings.rootsPath
                ? (refused.value.arrayValue ?? []).compactMap { $0.stringValue.flatMap { ChatRootValidator().refusal($0) } } : []
            throw PageError(code: "cmux.settings.invalid", message: reasons.first ?? String(describing: refused))
        } catch let userOnly as SettingUserOnly {
            throw PageError.userOnly(userOnly)
        }
        // setSetting returns once its own load applied the write (reloadAfterWrite), so the
        // page's next read is current without a second full load and apply.
    }
}
