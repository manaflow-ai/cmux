import AppKit; import CmuxNextAccounts; import CmuxNextActions; import CmuxNextAgentIntegrations; import CmuxNextAgentPane; import CmuxNextAgentUpdates; import CmuxNextApps; import CmuxNextCloud; import CmuxNextControl
import CmuxNextCloudUI; import CmuxNextDaemon; import CmuxNextDaemonService; import CmuxNextDesign; import CmuxNextHistoryPages; import CmuxNextHomeEngine; import CmuxNextKeys; import CmuxNextMacScreen; import CmuxNextPages; import CmuxNextRemoteLayerPane; import CmuxNextRemoteLocalhostService; import CmuxNextServer; import CmuxNextSettings; import CmuxNextSettingsWindow; import CmuxNextSidebarActions; import CmuxNextTerminal; import CmuxNextUpdater; import Foundation; import UniformTypeIdentifiers; import CmuxNextMobileHost; import CmuxNextWebUpdates
extension PageFactory {
    @concurrent private static func encodeJSON<Value: Encodable & Sendable>(_ value: Value) async throws -> Data {
        try JSONEncoder().encode(value)
    }
    @concurrent private static func decodeJSON<Value: Decodable & Sendable>(_ type: Value.Type, from data: Data) async throws -> Value {
        try JSONDecoder().decode(type, from: data)
    }
    @concurrent private static func json<Value: Encodable & Sendable>(_ value: Value) async throws -> CmuxNextSettings.JSONValue {
        try CmuxNextSettings.JSONValue.parse(JSONEncoder().encode(value))
    }

    func makeSettingsPageParts() -> (SettingsPageProvider, AppPageNativeProvider, [PageRoute], SettingsBackdropThumbnails)? {
        guard let settings = services.settings else { return nil }; let native = AppPageNativeProvider(services: services, page: .settings)
        let provider = makeSettingsProvider(settings: settings, native: native)
        let museumArt = configureSettingsAppearance(provider: provider, settings: settings)
        let routes = makeSettingsRoutes(provider: provider, native: native, museumArt: museumArt)
        let catalog = services.settingsWindow.backdropCatalog
        let dynamicResources = SettingsBackdropThumbnails(
            choices: catalog.catalog.choices,
            currentChoices: { catalog.catalog.choices },
            userImages: SettingsWindowService.userImages,
            museum: museumArt,
            iconPNG: { [weak services] icon in
                await SettingsIconAssets.png(icon, owner: services?.machines.local)
            }); return (provider, native, routes, dynamicResources)
    }
    private func makeSettingsProvider(settings: SettingsController, native: AppPageNativeProvider) -> SettingsPageProvider {
        let provider = SettingsPageProvider(settings: settings, domains: makeSettingsDomains(), hostSections: services.settingsWindow.pageHostSections(), wideningGate: services.wideningGate)
        configureSettingsProvider(provider: provider, settings: settings, native: native); return provider
    }
    private func makeSettingsDomains() -> @MainActor () -> [String: [String]] { { [weak services] in let themes: [String] = services?.themes.catalog.names ?? []; let fontFamilies: [String] = TerminalFontSetting.installedFamilies; let uiFontFamilies: [String] = AppFontSetting.installedFamilies; let sounds: [String] = services?.notifications.soundGate.soundNames ?? []; let recentFonts: [String] = services?.settings?.recentFonts.families ?? []; return ["themes": themes, "font_families": fontFamilies, "ui_font_families": uiFontFamilies, "sounds": sounds, "recent_fonts": recentFonts] } }
    private func configureSettingsProvider(provider: SettingsPageProvider, settings: SettingsController, native: AppPageNativeProvider) { configureSettingsBasics(provider: provider); let harnesses = makeSettingsHarnesses(native: native); configureSettingsHarnesses(provider: provider, harnesses: harnesses); configureSettingsModels(provider: provider, settings: settings, native: native, harnesses: harnesses); configureSettingsCloud(provider: provider, settings: settings); configureSettingsDevices(provider: provider); configureSettingsParts(provider: provider, settings: settings) }
    private func configureSettingsBasics(provider: SettingsPageProvider) { provider.removeDevice = { [weak services] id in await services?.devices.remove(id: id) }
        provider.setDeviceFullAccess = { [weak services] id, on in await services?.devices.setFullAccess(id: id, on: on) }
        provider.setJoinConsent = { [weak services] surface, on in
            guard let services, let surface = JoinConsentSurface(rawValue: surface) else { return nil }
            return await (surface == .signedInBrowsers ? services.settingsWindow.browserConsent : services.joinConsent).set(surface, on: on)
        }
        provider.personBacksGesture = { [weak services] uptime in services?.personInput.backs(uptime) ?? false }
        provider.sounds = NotificationSoundImport(host: services, gate: services.notifications.soundGate)
        provider.ownerConfirm = LocalDeviceOwnerAuthenticator()
        provider.setMachineVmHost = { _, _ in nil }
        provider.agents = services.agentHarnesses }
    private func makeSettingsHarnesses(native: AppPageNativeProvider) -> SettingsHarnesses {
        let harnessEnvironment: @MainActor () -> AcpmuxEnvironment? = { [weak services] in services.flatMap(QuitAgents.environment) }; let harnessOpenTerminal: @MainActor (String) async -> Bool = { [weak services] line in services?.inFrontPane { $0.newTerminalTab(typing: line + "\r") } ?? false }; let harnessRunUpdate: @MainActor (CmuxNextSettings.JSONValue, PageCallContext) async throws -> CmuxNextSettings.JSONValue = { [weak services] params, context in guard let services, let updates = services.agentHarnesses.updates else { throw PageError.closed }; do { return AgentCLIUpdateActions.toSettings(try await updates.runPage(AgentCLIUpdateActions.fromSettings(params), context: .init(authorized: context.userGesture || context.isConfirmedUser, opid: context.opid), registry: services.registry)) } catch let error as AgentCLIUpdatePageError { throw PageError(code: error.code, message: error.message, retryable: error.retryable) } }; let harnessUpdateState: @MainActor () -> CmuxNextSettings.JSONValue = { [weak services] in services?.agentHarnesses.updates.map { AgentCLIUpdateActions.toSettings($0.state) } ?? .array([]) }; let harnessRefreshUpdates: @MainActor () async -> Void = { [weak services] in await services?.agentHarnesses.updates?.refresh() }; let harnessOpenSignInPage: @MainActor (URL, [String]) async -> (@MainActor () -> Void)? = { [weak services, weak native] url, hosts in DefaultBrowserSignIn.open(url) { services?.linkOpener.openSignInPage(url, beside: native?.anchor(), stillOn: hosts) } }; return SettingsHarnesses(environment: harnessEnvironment, openTerminal: harnessOpenTerminal, runUpdate: harnessRunUpdate, updateState: harnessUpdateState, refreshUpdates: harnessRefreshUpdates, unsupported: { AgentHarnessStrings.unsupported }, openSignInPage: harnessOpenSignInPage, personOnlyMessage: { RefusalStrings.personOnlyFromPage }) }
    private func configureSettingsHarnesses(provider: SettingsPageProvider, harnesses: SettingsHarnesses) { (provider.accountsState, provider.accountsRun) = services.accounts.github.accountsPage(services.accounts.model, agentKeys: services.accounts.agentKeys, signIn: harnesses)
        provider.harnessesState = { harnesses.state }
        provider.helperBadges = { [weak services] in .object(((services?.pages.provider(.remoteLayer) as? RemoteLayerPageService)?.panes.badges.byPath ?? [:]).mapValues { .number(Double($0)) }) }
        provider.harnessesRun = { params, context in try await harnesses.run(params, context: context) } }
    private func configureSettingsModels(provider: SettingsPageProvider, settings: SettingsController, native: AppPageNativeProvider, harnesses: SettingsHarnesses) { var returnFromModelSignIn: [String: @MainActor () -> Void] = [:]
        let opened: @MainActor (String, @escaping @MainActor () -> Void) -> Void = { owner, back in returnFromModelSignIn.updateValue(back, forKey: owner)?() }
        let anchor: @MainActor () -> NSView? = { [weak native] in native?.anchor() }
        let modelEnvironment: @MainActor () async -> AcpmuxEnvironment? = { [weak services] in guard let services else { return nil }; if let host = services.agentTabs.host as? AcpmuxHost, let ready = try? await host.readyEnvironment() { return ready }; return QuitAgents.environment(services) }
        provider.loadSignInAccounts = { await harnesses.loadSignInAccounts(ready: modelEnvironment) }
        let modelActiveTeam: @MainActor () -> ActiveTeam? = { [weak services] in services?.accounts.activeTeam }; let modelOpenSignInPage: @MainActor (URL, String) -> Bool = { [weak services] url, owner in guard let services, let back = DefaultBrowserSignIn.open(url, inCmux: { services.linkOpener.openSignInPage(url, beside: anchor()) }) else { return false }; opened(owner, back); return true }; let modelOpenClaudeCallback: SettingsModels.CloudClaudeMachine.CallbackOpener = { [weak services] url, owner, scope in await DefaultBrowserSignIn.openCallback(url, scope: scope, opened: { opened(owner, $0) }) { await services?.chatSignIn.openSettings(url, daemon: nil, from: anchor().flatMap { services?.linkOpener.source(containing: $0) } ?? services?.windows.active?.focusedPane, callbackPort: AgentPaneSignInPage.callbackPort(url), owner: owner, checking: scope, onOpened: opened) == true } }; let modelCloseSignInPage: @MainActor (String) -> Void = { owner in returnFromModelSignIn.removeValue(forKey: owner)?() }; let models = SettingsModels.live(environment: modelEnvironment,
            settings: settings, activeTeam: modelActiveTeam,
            agentKeys: services.accounts.agentKeys, policy: services.accounts.modelsPolicy, cloudClaudeApproval: services.accounts.cloudClaudeApproval,
            openSignInPage: modelOpenSignInPage, openClaudeCallback: modelOpenClaudeCallback, closeSignInPage: modelCloseSignInPage, personOnlyMessage: { RefusalStrings.personOnlyFromPage })
        models.harnesses = harnesses
        models.onConnections = { [weak services] in services?.cloud.setup.connectionsChanged() }
        models.onSignInFailed = { [weak services] family, code in services?.cloud.setup.signInFailed(code, family: family) }
        provider.models = models }
    private func configureSettingsCloud(provider: SettingsPageProvider, settings: SettingsController) { let cloud = services.cloud
        let environments = CloudEnvironmentsSettings(
            available: { [weak cloud] in cloud?.auth.isSignedIn ?? false },
            list: { [weak cloud] in
                guard let cloud else { throw PageError.closed }
                return try await Self.encodeJSON(await cloud.appOps("cloud.environment.list", .object([:]), nil, .script))
            },
            save: { [weak cloud] args in
                guard let cloud else { throw PageError.closed }
                _ = try await cloud.appOps("cloud.environment.set", try await Self.decodeJSON(CmuxNextDaemon.JSONValue.self, from: args), UUID().uuidString, .user)
            },
            approvedCall: { [weak cloud] op, id, confirm in
                guard let cloud else { throw PageError.closed }
                do { _ = try await cloud.appServerApprovedCall(op, args: .object(["environment": .string(id)]), confirm: confirm) }
                catch is CancellationError { return false }
                return true
            },
            confirm: { [weak services] title, body, button in
                await withCheckedContinuation { continuation in
                    CloudPresenter.confirm(title, body, button: button, identifier: CloudPresenter.environmentConfirmIdentifier,
                                           in: services?.windows.active?.window) { continuation.resume(returning: $0) }
                }
            })
        provider.environments = environments
        provider.allotment = CloudAllotmentPage(available: { [weak cloud, weak settings] in settings?.snapshot.teamCompute == true && cloud?.auth.isSignedIn == true }, get: { [weak cloud] in try await Self.encodeJSON(await cloud?.appOps("cloud.allotment.get", .object([:]), nil, .script)) })
        provider.cloudPlan = { [weak cloud] in CloudSettingsPlanPage.json(cloud?.machines.cloudLimits) } }
    private func configureSettingsDevices(provider: SettingsPageProvider) { let devices = services.deviceHub.settingsModel
        devices.cloudHubDeviceIDs = { [weak services] in services?.devices.listing?.cloudHubDeviceIDs ?? [] }
        devices.openScreen = { [weak services] id in services?.openMacScreen(for: id, in: nil) }
        devices.shareThisMac = { [weak services] in _ = services?.registry.perform("macScreen.shareThisMac", invocation: ActionInvocation(origin: .page)) }
        provider.devicesState = { (try? await Self.json(devices.state)) ?? .null }
        provider.devicesWatch = { onEvent in SettingsPageProvider.watch({ devices.state }, encode: { (try? await Self.json($0)) ?? .null }, onEvent: onEvent) }
        provider.devicesRun = { [weak services] params in
            // The card came up: the browsers' switch reads acpmux again too (Settings may have been open a while).
            // task-owner: one read per card shown
            if params["action"]?.stringValue == "refresh" { Task { [browsers = services?.settingsWindow.browserConsent] in await browsers?.refresh() } }
            let run: MacScreenDevicesSettings.Run
            do {
                run = try await Self.decodeJSON(MacScreenDevicesSettings.Run.self, from: try await Self.encodeJSON(params))
            } catch {
                throw PageError.invalidParams("unknown devices action")
            }
            let result = await devices.run(run)
            return (try? await Self.json(result)) ?? .object([:])
        }
        provider.sharesList = { [weak services] in try await SettingsSharedLinks.list(services) }
        provider.sharesRevoke = { [weak services] id in try await SettingsSharedLinks.revoke(services, shareID: id) }
        provider.keys = SettingsKeys(requests: services.keyRequests, binary: { [bundled = services.bundledCLI] in await bundled.resolve() }, runProcess: { binary, arguments, stdin, timeout in let r = try await ProcessRunner.run(executable: binary, arguments: arguments, environment: nil, stdin: stdin, timeout: timeout, outputTailBytes: 4 * 1024 * 1024, clock: ContinuousClock()); return (r.status, r.stdout, r.stderr) })
        provider.devicesWatching = { on in if on { devices.beginWatching() } else { devices.endWatching() } } }
    private func configureSettingsParts(provider: SettingsPageProvider, settings: SettingsController) { let cloud = services.cloud; let cli: @MainActor () async -> URL? = { [bundled = services.bundledCLI] in await bundled.resolve() }
        let integrations = SettingsAgentIntegrations(cli: cli, agentTools: services.onboarding.agentTools); let tokens = SettingsDeveloperTokens(cli: cli); let archived = SettingsArchivedWorkspaces(host: .host(services), personOnly: RefusalStrings.personOnlyFromPage); let mcpServers = SettingsMcpServers(cli: cli, home: { [weak services] in await services?.catalogAcpmux()?.home }, openPage: { [weak services] url in _ = services?.linkOpener.openWeb(url, from: services?.windows.active?.focusedPane, background: false) }); let agentMcp = SettingsAgentMcpServers(cli: cli, enabled: { [weak settings] in settings?.snapshot.agentCustomization == true }, pickFolder: { [weak services] in await services?.viewers.picker.open(.init(choose: .folders))?.first }); let agentHooks = SettingsAgentHooks(cli: cli, enabled: { [weak settings] in settings?.snapshot.agentCustomization == true }); let hub = integrationsHub; let connections = SettingsConnections(cli: cli, linkScheme: { [weak services] in services?.linkScheme ?? "cmux" }, openInBrowser: { [weak services] url in if services?.cloud.auth.openSignInInApp?(url) != true { LinkRouter.shared.open(url, in: .system) } }); let agentSkills = SettingsAgentSkills(cli: cli, enabled: { [weak services] in services?.settings?.snapshot.agentCustomization == true }, workingFolder: { [weak services] in services.flatMap { s in s.windows.active.flatMap { s.fileExplorers.folder(focusedIn: $0) } } }, openFile: { [weak services] url in _ = services?.linkOpener.openFile(url, from: services?.windows.active?.focusedPane, asText: true) }); let cloudAccess = services.cloudPlatformAccess; let vault = SettingsVaultPart(vault: cloudAccess.vault()) { [weak provider] context in guard let provider else { throw SettingsPageProvider.personOnly }; try provider.requirePersonsGesture(context) }
        let autocloud = SettingsAutomationsCloud(cli: cli, enabled: { true })
        let includedModels = CloudInferenceSettingsPart(inference: services.cloud.includedInference, signedIn: { [weak cloud] in cloud?.isSignedIn == true }) { [weak provider] context in guard let provider else { throw SettingsPageProvider.personOnly }; try provider.requirePersonsGesture(context) }
        let helperApps = SettingsHelperApps(host: .init { [weak services] method, params in guard let router = services?.apps.controlRouter else { return nil }; switch await router.handle(ControlRequest(method: method, params: params)) { case .success(let value): return .value(value); case .failure(let error): return .refused(error.message) } }, personOnly: RefusalStrings.personOnlyFromPage); let settingsParts: [String: any PageProvider] = [SettingsArchivedWorkspaces.listOp: archived, SettingsArchivedWorkspaces.runOp: archived, SettingsHelperApps.listOp: helperApps, SettingsHelperApps.runOp: helperApps, SettingsIntegrationsHub.stateOp: hub, SettingsIntegrationsHub.runOp: hub, SettingsDeveloperTokens.stateOp: tokens, SettingsDeveloperTokens.runOp: tokens, SettingsConnections.stateOp: connections, SettingsConnections.runOp: connections, SettingsAutomationsCloud.stateOp: autocloud, SettingsAutomationsCloud.runOp: autocloud, "cmux.settings.integrations.state": integrations, "cmux.settings.integrations.run": integrations, "cmux.settings.agentTools.state": integrations, "cmux.settings.agentTools.run": integrations, SettingsMcpServers.stateOp: mcpServers, SettingsMcpServers.runOp: mcpServers, SettingsAgentMcpServers.stateOp: agentMcp, SettingsAgentMcpServers.runOp: agentMcp, SettingsAgentHooks.stateOp: agentHooks, SettingsAgentHooks.runOp: agentHooks, SettingsAgentSkills.stateOp: agentSkills, SettingsAgentSkills.runOp: agentSkills, CustomizeTryOnPage.op: CustomizeTryOnPage(cli: cli), SettingsCustomizeLibrary.op: SettingsCustomizeLibrary(cli: cli, settingsFile: { settings.file.url }), SettingsCustomizeLibrary.checklistOp: SettingsCustomizeLibrary(cli: cli, settingsFile: { settings.file.url }), SettingsAgentConfig.op: SettingsAgentConfig(cli: cli, enabled: { settings.snapshot.agentCustomization }, openFile: { [weak services] url in _ = services?.linkOpener.openFile(url, from: services?.windows.active?.focusedPane, asText: true) }), SettingsLooks.op: SettingsLooks(cli: cli, settingsFile: { settings.file.url }), SettingsBillingUsage.summaryOp: services.settingsWindow.billingUsage, SettingsAccountDelete.op: SettingsAccountDelete.confirming(configuration: services.cloud.configuration, auth: services.cloud.auth, labeler: { [labels = services.accounts.labels] in await labels.labeler() }, signOut: { [weak services] in await services?.cloud.signOut() }), AgentPaneCloudEnvironmentSettingsPart.op: AgentPaneCloudEnvironmentSettingsPart(run: cloudAccess.run), SettingsVaultPart.stateOp: vault, SettingsVaultPart.runOp: vault, CloudInferenceSettingsPart.getOp: includedModels, CloudInferenceSettingsPart.setOp: includedModels]; provider.parts = settingsParts }

    private func configureSettingsAppearance(provider: SettingsPageProvider, settings: SettingsController) -> MuseumArtSession {
        provider.setTheme = { [weak services] level, spec in try services?.settingsWindow.setPageTheme(level: level, spec: spec) }
        provider.acceptsTheme = { [weak services] text in services?.settingsWindow.acceptsTheme(text) ?? false }
        provider.themeColors = { [weak services] in (services?.themes.catalog).map { c in c.names.compactMap { c.colors[$0] } } ?? [] }
        let registry = services.registry
        provider.sectionActions = { section in
            .array(SettingsSchema.actions(in: section).compactMap { id in
                guard let descriptor = registry.descriptor(for: id), registry.settingOffReason(id) == nil else { return nil }
                return ["id": .string(id.rawValue), "title": .string(descriptor.title), "enabled": .bool(registry.isAvailable(id)),
                        "hint": descriptor.hint.map(CmuxNextSettings.JSONValue.string) ?? .null]
            })
        }
        provider.pickFolders = { [weak services] in
            guard let urls = await services?.viewers.picker.open(.init(choose: .folders, allowsMultiple: true)) else { return nil }
            let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
            return urls.map { url in
                let path = url.standardizedFileURL.path
                return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
            }
        }
        provider.themeOverrides = { GhosttyRuntime.shared.configDiagnosticsSnapshot?.colorOverrides ?? [] }
        provider.openThemeOverride = { [weak services] override in
            services?.linkOpener.openFile(URL(fileURLWithPath: override.file), from: services?.windows.active?.focusedPane, asText: true, at: FilePosition(line: override.line), besideChat: true) ?? false
        }
        provider.openThemeFile = SettingsThemeFileOpener(cli: { [bundled = services.bundledCLI] in await bundled.resolve() }, settingsFile: { settings.file.url }, root: { settings.snapshot.root }) { [weak services] in
            guard let window = services?.windows.active, window.shownTopPage == nil, let pane = window.focusedPane else { return nil }
            return { [weak services, weak pane] url in pane.map { services?.linkOpener.openFile(url, from: $0, asText: true, besideChat: true) ?? false } ?? false }
        }
        provider.themeFiles = SettingsThemeFiles(
            folders: {
                .init(resources: GhosttyRuntime.resourcesDirectory(), home: FileManager.default.homeDirectoryForCurrentUser,
                      environment: ProcessInfo.processInfo.environment)
            },
            reload: { [weak services] in await services?.themes.catalog.reload() },
            pickFile: { [weak services] in await services?.viewers.picker.open(.init(choose: .files))?.first })
        provider.backdropImages = SettingsWindowService.userImages.map { images in
            SettingsBackdropImages(images: images) { [weak services] in
                await services?.viewers.picker.open(.init(choose: .files, types: [.image, .movie]))?.first
            }
        }
        let museumArt = MuseumArtSession()
        provider.museumArt = museumArt
        provider.workspaceBackgrounds = SettingsWorkspaceBackgrounds(
            title: { [weak services] id in services?.workspace(id: id)?.displayName },
            value: { [weak services] id in services?.themes.workspaceBackground(id) },
            set: { [weak services] value, id in services?.themes.setWorkspaceBackground(value, for: id) },
            preview: { [weak services] value, id in services?.themes.previewWorkspaceBackground(value, for: id) },
            opacity: SettingsWorkspaceOpacity(
                value: { [weak services] id in services?.themes.workspaceOpacity(id) },
                set: { [weak services] value, id in services?.themes.setWorkspaceOpacity(value, for: id) },
                preview: { [weak services] value, id in services?.themes.previewWorkspaceOpacity(value, for: id) }))
        let historyFile = services.daemon.settingsFile; let history = SettingsHistoryPage(read: { try await historyFile.history() }, write: { try await historyFile.historyWrite($0, params: $1, idempotencyKey: $2) }, settings: settings, writer: SettingsPageProvider.writer, personOnly: SettingsPageProvider.personOnly); SettingsHistoryPage.ops.forEach { provider.parts[$0] = history }
        return museumArt
    }

    private func makeSettingsRoutes(provider: SettingsPageProvider, native: AppPageNativeProvider, museumArt: MuseumArtSession) -> [PageRoute] {
        let images = provider.backdropImages.map { images in
            BackdropImagesPageProvider(images: images.images, use: { [weak provider] in try await provider?.useBackdropImage($0) ?? "" },
                                       inUse: { [weak services] in services?.settings?.snapshot.backdropSelection }, settings: services.settings,
                                       pickFolder: { [weak services] in await services?.viewers.picker.open(.init(choose: .folders))?.first })
        }
        let cloudProvider = Self.cloudProvider(cloud: services.cloud)
        native.forward = { try await cloudProvider.call($0, params: $1, context: $2) }
        var routes: [PageRoute] = [PageRoute(prefix: "cmux.settings.slack.", provider: SlackPageProvider.live(configuration: services.cloud.configuration, auth: services.cloud.auth, identity: services.cloud.installIdentity, chief: { [weak services] in services?.home.cloudChiefs.slackChief?.id })), PageRoute(prefix: "cmux.settings.", provider: provider), PageRoute(prefix: "cmux.cloud.", provider: cloudProvider), PageRoute(prefix: "cmux.app.", provider: PageGestureActionProvider(page: .settings, wrapping: native, backs: provider.personBacksGesture, refusal: JoinConsentStrings.personOnly)),
                      PageRoute(prefix: ChiefProfilePageRoute.prefix, provider: ChiefProfilePageRoute(owner: services.home.chief)),
                      PageRoute(prefix: ChiefBackendPageRoute.prefix, provider: services.agentHarnesses.chiefBackendPage),
                      PageRoute(prefix: WorktreeSetupPageRoute.prefix, provider: WorktreeSetupPageRoute(connection: { [weak services] in services?.machines.local.connection }, pickFolder: { [weak services] in await services?.viewers.picker.open(.init(choose: .folders))?.first }, gitHubRepos: { [picker = CloudGitHubPicker(auth: services.cloud.auth, identity: services.cloud.installIdentity)] in await picker.repos(query: $0) })),
                      PageRoute(prefix: ExtensionSettingsPageRoute.prefix, provider: ExtensionSettingsPageRoute(apps: services.apps.client) { [weak services] in services?.machines.local.connection }),
                      PageRoute(prefix: "cmux.settings.mobile.", provider: MobilePageProvider(host: services.iphone)),
                      PageRoute(prefix: PhoneAccessPageRoute.prefix, provider: PhoneAccessPageRoute { [weak services] in await services?.agentPermissions.phoneAccess.grant(named: $0) ?? false }),
                      PageRoute(prefix: ChannelsPageProvider.prefix,
                                provider: ChannelsPageProvider(updater: services.updater, daemon: { @MainActor [weak services, daemons = services.acpmuxDaemons] in
                                    guard let environment = services.flatMap(QuitAgents.environment) else { return nil }
                                    return (AcpmuxDaemonSummary.title, await AcpmuxDaemonSummary.current(environment, daemons: daemons).text)
                                }, machines: { [updates = services.daemonUpdates] in PageFactory.otherMachines(updates.board) },
                                updateMachine: { [updates = services.daemonUpdates] id in
                                    await updates.board.update(id) { await updates.policy.retry($0) }
                                        ? nil : DaemonUpdateBoard.updateRefused
                                })),
                      PageRoute(prefix: WebUpdatesPageProvider.prefix, provider: WebUpdatesPageProvider()),
                      PageRoute(prefix: AppUpdatePageProvider.prefix, provider: AppUpdatePageProvider(updater: services.updater)), PageRoute(prefix: AppLanguageRelaunchRoute.prefix, provider: AppLanguageRelaunchRoute(updater: services.updater, app: Bundle.main.bundleURL)),
                      PageRoute(prefix: ContextMenusPageProvider.prefix, provider: services.settingsWindow.contextMenusRoute),
                      PageRoute(prefix: SettingsTailnet.prefix, provider: SettingsTailnet(environment: { [weak services] in services.flatMap(QuitAgents.environment) }, cli: { [bundled = services.bundledCLI] in await bundled.resolve() }, personOnlyMessage: { RefusalStrings.personOnlyFromPage })),
                      PageRoute(prefix: ServerSettingsPageRoute.prefix, provider: ServerSettingsPageRoute(
                          confirmRestart: { [weak services] in services?.serverUpdates.confirmRestart(kind: $0, host: $1) },
                          pair: { [weak services] in services?.registry.perform("server.showPanel") }))]
        routes += (images.map { [PageRoute(prefix: BackdropImagesPageProvider.prefix, provider: $0)] } ?? [])
        return routes
    }
}
