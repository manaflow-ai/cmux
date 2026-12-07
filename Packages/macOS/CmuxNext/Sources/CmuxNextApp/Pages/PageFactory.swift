import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentIntegrations
import CmuxNextAgentPane
import CmuxNextApps
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextHistoryPages
import CmuxNextHomeEngine
import CmuxNextKeys
import CmuxNextMacScreen
import CmuxNextPages
import CmuxNextRemoteLocalhostService
import CmuxNextServer
import CmuxNextSettings
import CmuxNextSettingsWindow
import CmuxNextSidebarActions
import CmuxNextTerminal
import CmuxNextUpdater
import Foundation
import UniformTypeIdentifiers
import CmuxNextMobileHost
import CmuxNextWebUpdates

/// Builds the app's React pages with their routes (its own type, not an `AppServices` member:
/// that type's line budget is frozen).
@MainActor
struct PageFactory {
    unowned let services: AppServices

    /// The History page (react-pages.md 2): ``HistoryCookieBackupsPageProvider`` takes `cmux.history.` (the app's
    /// cookie backups, a remove or clear only on a click) and relays the rest. Nil only when the resources are missing.
    func historyWebPage() -> PageWebView? {
        let backups = HistoryCookieBackupsPageProvider { [weak services] in services?.browserHost?.driver.cookieBackups }
        backups.relay = DaemonPageRelay(services: services)
        backups.history = services.history
        services.history.pages.add(backups)
        let routes = [PageRoute(prefix: "cmux.history.", provider: backups)] + pageRoutes(for: .history)
        guard let page = services.pageHostPool.claim(.history, routes: routes,
                                                      window: services.windows.active?.window, focus: false)
            ?? PageWebView(descriptor: .history, routes: routes) else { return nil }
        backups.anchor = { [weak page] in page }
        PageConnectionWatch(page: page, store: services.machines.local.store).start()
        return page
    }

    /// The Stashed Tabs page (``StashPageProvider``): the daemon's `stash.list` and `stash.import`
    /// through the relay, restore and delete in the app. `route` `#/import` opens its OneTab box.
    func stashWebPage(route: String?) -> PageWebView? {
        let relay = DaemonPageRelay(services: services)
        let stash = StashPageProvider(stash: services.historyPage.stash, relay: relay)
        let routes = [PageRoute(prefix: "cmux.stash.", provider: stash)]
        guard let page = PageWebView(descriptor: .stash, routes: routes, route: route) else { return nil }
        stash.anchor = { [weak page] in page }
        PageConnectionWatch(page: page, store: services.machines.local.store).start()
        return page
    }

    /// The Feed page (plans/cmux-next/feed-page.md) on `route` (`#/needs-you` for Chief Home, `#/inbox` for the Feed top page); nil only when the page resources
    /// are missing. `cmux.feed.` goes to the daemon's feed client through the page relay, `cmux.app.` runs the page's actions (open an item, a
    /// GitHub action, Settings), `cmux.settings.hub.` (with Chief's `hub`) its integrations hub approval cards.
    func feedWebPage(route: String, hub: SettingsIntegrationsHub? = nil) -> PageWebView? {
        let relay = DaemonPageRelay(services: services)
        let native = AppPageNativeProvider(services: services, page: .feed)
        native.forward = { op, params, context in try await relay.call(op, params: params, context: context) }
        let routes = [PageRoute(prefix: "cmux.feed.", provider: relay), PageRoute(prefix: "cmux.app.", provider: native)] + (hub.map { [PageRoute(prefix: "cmux.settings.hub.", provider: $0)] } ?? [])
        guard let page = PageWebView(descriptor: .feed, routes: routes, route: route) else { return nil }
        native.anchor = { [weak page] in page }
        PageConnectionWatch(page: page, store: services.machines.local.store).start()
        return page
    }

    var integrationsHub: SettingsIntegrationsHub { SettingsIntegrationsHub(cli: { [bundled = services.bundledCLI] in await bundled.resolve() }, answerApproval: HubApprovalAnswer.poster(auth: services.cloud.auth) { [weak services] in services.map { !$0.registry.disabledFeatures.contains(.cloud) && $0.cloud.mayCallCloud } ?? false }) } // Settings > Integrations and Chief's cards; answers carry the Cloud bearer
    /// The App Store page (react-pages.md 3, apps-web-DESIGN.md) on `route` (`#/discover?app=<id>`,
    /// `#/installed`); nil only when the page resources are missing.
    /// `cmux.apps.` goes to the daemon relay behind the native sheet of ``AppsPageConfirmations``
    /// (the sheet reads the listing first so it can name the scopes); `glyph/` is ``AppsGlyphResource``.
    func appsWebPage(route: String?) -> PageWebView? {
        let confirming = appsStoreProvider(fromPage: true)
        let native = AppPageNativeProvider(services: services, page: .apps)
        let routes = [AppsNewTabPageProvider.route(personOnly: RefusalStrings.personOnlyFromPage) { [weak services] in services?.settings }, PageRoute(prefix: "cmux.apps.", provider: confirming), PageRoute(prefix: "cmux.app.", provider: PageGestureActionProvider(page: .apps, wrapping: native)), AppsPanelsPageProvider.route(services.apps.client)]
        guard let page = PageWebView(descriptor: .apps, routes: routes, route: route, dynamicResources: AppsGlyphResource()) else { return nil }
        confirming.anchor = { [weak page] in page }
        native.anchor = { [weak page] in page }
        PageConnectionWatch(page: page, store: services.machines.local.store).start()
        return page
    }

    /// The App Store's `cmux.apps.*` calls: the daemon relay behind the native consent card of
    /// ``AppsPageConfirmations`` (the card reads the listing first so it can name the scopes). The
    /// App Store page and the `app.install` / `app.remove` actions (CLI, palette, MCP) share it, so
    /// cards match; on the page (`fromPage`) the Install click of a read-only app is the person's own, so no card.
    func appsStoreProvider(fromPage: Bool = false) -> ConfirmingPageProvider {
        // The organization's DisabledFeatures `apps` turns the store off (the same transport state
        // the native store reads), checked on every call.
        let relay = PolicyGatedPageProvider(inner: DaemonPageRelay(services: services)) { [weak apps = services.apps] in
            apps?.transport.turnedOff
        }
        return ConfirmingPageProvider(inner: relay, presenter: DialogPageConfirmationPresenter(), unconfirmed: { AppsPageConfirmations().unconfirmed($0, params: $1) }) { op, params in
            guard AppsPageConfirmations().needsDetail(op, params: params, fromPage: fromPage), let app = params["app"]?.stringValue else { return nil }
            let detail = try? await relay.call("cmux.apps.catalog.get", params: ["app": .string(app)],
                                               context: PageCallContext(page: PageDescriptor.apps.id))
            return AppsPageConfirmations().confirmation(op: op, params: params, detail: detail, fromPage: fromPage)
        }
    }

    /// The Cloud app page (cmux.cloud) with the machine list layout from Debug Settings. Its
    /// namespace runs on the Cloud app server through the local daemon (``CloudPageProvider``);
    /// sign-in and sign-out run the app's own account flow after the native sheet.
    func cloudWebPage() -> PageWebView? {
        let native = AppPageNativeProvider(services: services, page: .cloud)
        let cloud = Self.cloudProvider(cloud: services.cloud)
        native.forward = { op, params, context in try await cloud.call(op, params: params, context: context) }
        let routes = [PageRoute(prefix: "cmux.cloud.", provider: cloud), PageRoute(prefix: "cmux.app.", provider: native), PageRoute(prefix: BillingStatusPageProvider.op, provider: BillingStatusPageProvider { [weak services] in services?.cloud.isSignedIn == true ? services?.accounts.billingClient : nil })]
        let attributes = ["cloud-machines-layout": PageTunables.cloudMachinesLayout.value.rawValue]
        let page = services.pageHostPool.claim(.cloud, routes: routes,
                                               documentAttributes: attributes,
                                               window: services.windows.active?.window, focus: false)
            ?? PageWebView(descriptor: .cloud, routes: routes, documentAttributes: attributes)
        native.anchor = { [weak page] in page }
        if let page { PageConnectionWatch(page: page, store: services.machines.local.store).start() }
        return page
    }

    /// The Cloud page's provider for `cloud`: the Cloud app server's ops through the credential relay.
    static func cloudProvider(cloud account: CloudService) -> CloudPageProvider {
        CloudPageProvider(op: account.appOps,
                          signIn: { [weak account] in await account?.auth.signIn() ?? false },
                          signOut: { [weak account] in await account?.signOut() },
                          account: { [weak account] in
                              CloudPageProvider.accountValue(signedIn: account?.isSignedIn ?? false, user: account?.auth.user?.id,
                                                             team: account?.auth.teamID, signInBackend: account?.configuration.signInBackendLine)
                          })
    }

    /// Settings' engine options: WebKit, so an open claims the pool's painted spare (``PageWebKitReason/pooledInstantOpen``).
    static let settingsEngineOptions = PageEngineOptions(requiresWebKit: .pooledInstantOpen)

    /// The React Settings page (R82) on `route` (`#/settings/<section>?focus=<key>`). Its namespace
    /// goes to `SettingsPageProvider` (interim owner; the daemon relay once the config actor
    /// serves `settings.*`), `cmux.app.` to the native ops.
    func settingsPage(route: String?) -> PageWebView? {
        guard let settings = services.settings else { return nil }
        let provider = SettingsPageProvider(settings: settings, domains: { [weak services] in
            ["themes": services?.themes.catalog.names ?? [], "font_families": TerminalFontSetting.installedFamilies, "ui_font_families": AppFontSetting.installedFamilies, "sounds": services?.notifications.soundGate.soundNames ?? [], "recent_fonts": services?.settings?.recentFonts.families ?? []]
        }, hostSections: services.settingsWindow.pageHostSections(), wideningGate: services.wideningGate)
        provider.removeDevice = { [weak services] id in await services?.devices.remove(id: id) }
        provider.setDeviceFullAccess = { [weak services] id, on in await services?.devices.setFullAccess(id: id, on: on) }
        provider.setJoinConsent = { [weak services] surface, on in
            guard let services, let surface = JoinConsentSurface(rawValue: surface) else { return nil }
            return await services.joinConsent.set(surface, on: on)
        }
        provider.personBacksGesture = { [weak services] uptime in services?.personInput.backs(uptime) ?? false }
        provider.sounds = NotificationSoundImport(host: services, gate: services.notifications.soundGate) // AppServices lives as long as the app
        // Touch ID or the password, which every turn-on of Full access or Dedicated agent machine needs.
        provider.ownerConfirm = LocalDeviceOwnerAuthenticator()
        provider.setMachineVmHost = { [weak services] id, on in
            guard let services else { return nil }
            return await services.cloudVmHost.set(id, on: on, reachable: services.settingsWindow.vmHostReach(id) == true)
        }
        provider.agents = services.agentHarnesses
        let native = AppPageNativeProvider(services: services, page: .settings)
        let harnesses = SettingsHarnesses(
            environment: { [weak services] in services.flatMap(QuitAgents.environment) },
            openTerminal: { [weak services] line in services?.inFrontPane { $0.newTerminalTab(typing: line + "\r") } ?? false },
            runUpdate: { [weak services] params, context in
                guard let services, let updates = services.agentHarnesses.updates else { throw PageError.closed }
                return try await updates.runPage(params, context: context, registry: services.registry)
            },
            updateState: { [weak services] in services?.agentHarnesses.updates?.state ?? .array([]) },
            refreshUpdates: { [weak services] in await services?.agentHarnesses.updates?.refresh() },
            unsupported: { AgentHarnessStrings.unsupported },
            openSignInPage: { [weak services, weak native] url, hosts in services?.linkOpener.openSignInPage(url, beside: native?.anchor(), stillOn: hosts) })
        (provider.accountsState, provider.accountsRun) = services.accounts.github.accountsPage(services.accounts.model, agentKeys: services.accounts.agentKeys, signIn: harnesses)
        provider.harnessesState = { harnesses.state }
        provider.harnessesRun = { params, context in try await harnesses.run(params, context: context) }
        var returnFromModelSignIn: [String: @MainActor () -> Void] = [:]
        let opened: AppServices.ModelSignInOpened = { owner, back in returnFromModelSignIn.updateValue(back, forKey: owner)?() }
        let anchor: @MainActor () -> NSView? = { [weak native] in native?.anchor() }
        // The host's lookup starts the daemon; when it does not answer (no host of that kind, a lookup that
        // failed) the card still asks this build's own acpmux, as the Agents card's reads do.
        let modelEnvironment: @MainActor () async -> AcpmuxEnvironment? = { [weak services] in
            guard let services else { return nil }
            if let host = services.agentTabs.host as? AcpmuxHost, let ready = try? await host.readyEnvironment() { return ready }
            return QuitAgents.environment(services)
        }
        provider.loadSignInAccounts = { await harnesses.loadSignInAccounts(ready: modelEnvironment) }
        let models = SettingsModels.live(environment: modelEnvironment,
            settings: settings, activeTeam: { [weak services] in services?.accounts.activeTeam },
            agentKeys: services.accounts.agentKeys, policy: services.accounts.modelsPolicy, cloudClaudeApproval: services.accounts.cloudClaudeApproval,
            openSignInPage: { [weak services] url, owner in
                guard let services else { return false }
                opened(owner, services.linkOpener.openSignInPage(url, beside: anchor()))
                return true
            },
            openClaudeCallback: { [weak services] url, owner, scope in
                await services?.chatSignIn.openSettings(url, daemon: nil, from: anchor().flatMap { services?.linkOpener.source(containing: $0) } ?? services?.windows.active?.focusedPane,
                                                        callbackPort: AgentPaneSignInPage.callbackPort(url), owner: owner, checking: scope, onOpened: opened) == true
            },
            closeSignInPage: { owner in returnFromModelSignIn.removeValue(forKey: owner)?() }
        )
        models.harnesses = harnesses
        services.settingsClaudeLogin(beside: anchor, onOpened: opened).install(on: models, setup: services.cloud.setup)
        models.onConnections = { [weak services] in
            services?.cloud.setup.connectionsChanged()
            services?.cloud.agentCredentials.credentialConnectionsChanged()
        }
        models.cloudRunnerConnectWait = CloudStartSession.connectWait
        models.cloudUnlinkedMachines = { [weak services] in
            guard let services else { return [] }
            return Set(services.cloud.listedMachineIDs.filter { services.machines.session($0)?.daemon.isLive != true })
        }
        models.cloudHarnesses = { [weak services] subscription, offline in
            guard let services else { return ([], false) }
            let candidates = services.cloud.listedMachineIDs.subtracting(offline)
            let confirmed = candidates.compactMap { services.machines.session($0)?.credentialHarnesses(subscription: subscription) }
            return (Set(confirmed.flatMap { $0 }), confirmed.count < candidates.count)
        }
        provider.models = models
        let cloud = services.cloud
        let environments = CloudEnvironmentsSettings(
            available: { [weak cloud] in cloud?.auth.isSignedIn ?? false },
            list: { [weak cloud] in
                guard let cloud else { throw PageError.closed }
                return try JSONEncoder().encode(await cloud.appOps("cloud.environment.list", .object([:]), nil, .script))
            },
            save: { [weak cloud] args in
                guard let cloud else { throw PageError.closed }
                _ = try await cloud.appOps("cloud.environment.set", try JSONDecoder().decode(CmuxNextDaemon.JSONValue.self, from: args), UUID().uuidString, .user)
            },
            approvedCall: { [weak cloud] op, id, confirm in
                guard let cloud else { throw PageError.closed }
                do { _ = try await cloud.appServerApprovedCall(op, args: .object(["environment": .string(id)]), confirm: confirm) }
                catch CloudMachineCreateFlow.Failure.declined { return false }
                return true
            },
            confirm: { [weak services] title, body, button in
                await withCheckedContinuation { continuation in
                    CloudPresenter.confirm(title, body, button: button, identifier: CloudPresenter.environmentConfirmIdentifier,
                                           in: services?.windows.active?.window) { continuation.resume(returning: $0) }
                }
            }, defaultImage: { [weak services] in services?.settings.map { CloudNewWorkspaceSetting().defaultImage(in: $0.snapshot.root) } }) // rebuilt when stale
        provider.environments = environments
        provider.allotment = CloudAllotmentPage(available: { [weak cloud, weak settings] in settings?.snapshot.teamCompute == true && cloud?.auth.isSignedIn == true }, get: { [weak cloud] in try JSONEncoder().encode(await cloud?.appOps("cloud.allotment.get", .object([:]), nil, .script)) })
        provider.cloudPlan = { [weak cloud] in CloudSettingsPlanPage.json(cloud?.machines.cloudLimits) }
        let devices = services.deviceHub.settingsModel
        devices.openScreen = { [weak services] id in services?.openMacScreen(for: id, in: nil) }
        devices.shareThisMac = { [weak services] in _ = services?.registry.perform("macScreen.shareThisMac", invocation: ActionInvocation(origin: .page)) }
        provider.devicesState = { (try? JSONValue.parse(JSONEncoder().encode(devices.state))) ?? .null }
        provider.devicesRun = { params in
            let run: MacScreenDevicesSettings.Run
            do {
                run = try JSONDecoder().decode(MacScreenDevicesSettings.Run.self,
                                               from: JSONSerialization.data(withJSONObject: params.foundationObject))
            } catch {
                throw PageError.invalidParams("unknown devices action")
            }
            let result = await devices.run(run)
            return (try? JSONValue.parse(JSONEncoder().encode(result))) ?? .object([:])
        }
        provider.sharesList = { [weak services] in try await SettingsSharedLinks.list(services) }
        provider.sharesRevoke = { [weak services] id in try await SettingsSharedLinks.revoke(services, shareID: id) }
        provider.keys = SettingsKeys(requests: services.keyRequests, binary: { [bundled = services.bundledCLI] in await bundled.resolve() })
        provider.devicesWatching = { on in if on { devices.beginWatching() } else { devices.endWatching() } }
        let cli: @MainActor () async -> URL? = { [bundled = services.bundledCLI] in await bundled.resolve() }
        let integrations = SettingsAgentIntegrations(cli: cli, agentTools: services.onboarding.agentTools), tokens = SettingsDeveloperTokens(cli: cli), archived = SettingsArchivedWorkspaces(host: .host(services), personOnly: RefusalStrings.personOnlyFromPage), mcpServers = SettingsMcpServers(cli: cli, home: { [weak services] in await services?.catalogAcpmux()?.home }, openPage: { [weak services] url in _ = services?.linkOpener.openWeb(url, from: services?.windows.active?.focusedPane, background: false) }), agentMcp = SettingsAgentMcpServers(cli: cli, enabled: { [weak settings] in settings?.snapshot.agentCustomization == true }, pickFolder: { [weak services] in await services?.viewers.picker.open(.init(choose: .folders))?.first }), agentHooks = SettingsAgentHooks(cli: cli, enabled: { [weak settings] in settings?.snapshot.agentCustomization == true }), hub = integrationsHub, autocloud = SettingsAutomationsCloud(cli: cli, enabled: { [weak settings] in settings?.snapshot.autoCloudLab == true }), connections = SettingsConnections(cli: cli, linkScheme: { [weak services] in services?.linkScheme ?? "cmux" }, openInBrowser: { [weak services] url in if services?.cloud.auth.openSignInInApp?(url) != true { LinkRouter.shared.open(url, in: .system) } }), agentSkills = SettingsAgentSkills(cli: cli, enabled: { [weak services] in services?.settings?.snapshot.agentCustomization == true }, workingFolder: { [weak services] in services.flatMap { s in s.windows.active.flatMap { s.fileExplorers.folder(focusedIn: $0) } } }, openFile: { [weak services] url in _ = services?.linkOpener.openFile(url, from: services?.windows.active?.focusedPane, asText: true) }), cloudAccess = services.cloudPlatformAccess, vault = SettingsVaultPart(vault: cloudAccess.vault()) { [weak provider] context in guard let provider else { throw SettingsPageProvider.personOnly }; try provider.requirePersonsGesture(context) }
        // Settings > Cloud > Included models: the control plane's status; agreeing to shared-data mode takes the person's own click.
        let includedModels = CloudInferenceSettingsPart(inference: services.cloud.includedInference, signedIn: { [weak cloud] in cloud?.isSignedIn == true }) { [weak provider] context in guard let provider else { throw SettingsPageProvider.personOnly }; try provider.requirePersonsGesture(context) }
        provider.parts = [SettingsArchivedWorkspaces.listOp: archived, SettingsArchivedWorkspaces.runOp: archived, SettingsIntegrationsHub.stateOp: hub, SettingsIntegrationsHub.runOp: hub, SettingsDeveloperTokens.stateOp: tokens, SettingsDeveloperTokens.runOp: tokens, SettingsConnections.stateOp: connections, SettingsConnections.runOp: connections, SettingsAutomationsCloud.stateOp: autocloud, SettingsAutomationsCloud.runOp: autocloud, "cmux.settings.integrations.state": integrations, "cmux.settings.integrations.run": integrations, "cmux.settings.agentTools.state": integrations, "cmux.settings.agentTools.run": integrations, SettingsMcpServers.stateOp: mcpServers, SettingsMcpServers.runOp: mcpServers, SettingsAgentMcpServers.stateOp: agentMcp, SettingsAgentMcpServers.runOp: agentMcp, SettingsAgentHooks.stateOp: agentHooks, SettingsAgentHooks.runOp: agentHooks, SettingsAgentSkills.stateOp: agentSkills, SettingsAgentSkills.runOp: agentSkills, CustomizeTryOnPage.op: CustomizeTryOnPage(cli: cli), SettingsCustomizeLibrary.op: SettingsCustomizeLibrary(cli: cli, settingsFile: { settings.file.url }), SettingsCustomizeLibrary.checklistOp: SettingsCustomizeLibrary(cli: cli, settingsFile: { settings.file.url }), SettingsAgentConfig.op: SettingsAgentConfig(cli: cli, enabled: { settings.snapshot.agentCustomization }, openFile: { [weak services] url in _ = services?.linkOpener.openFile(url, from: services?.windows.active?.focusedPane, asText: true) }), SettingsLooks.op: SettingsLooks(cli: cli, settingsFile: { settings.file.url }), SettingsBillingUsage.summaryOp: SettingsBillingUsage(cli: cli, planName: { BillingStrings.planName($0) }, accountUsage: { [weak cloud] in guard let cloud, cloud.isSignedIn else { return nil }; return await cloud.includedInference.accountUsage() }), SettingsAccountDelete.op: SettingsAccountDelete.confirming(configuration: services.cloud.configuration, auth: services.cloud.auth, labeler: { [labels = services.accounts.labels] in await labels.labeler() }, signOut: { [weak services] in await services?.cloud.signOut() }), AgentPaneCloudEnvironmentSettingsPart.op: AgentPaneCloudEnvironmentSettingsPart(run: cloudAccess.run), SettingsVaultPart.stateOp: vault, SettingsVaultPart.runOp: vault, CloudInferenceSettingsPart.getOp: includedModels, CloudInferenceSettingsPart.setOp: includedModels]
        provider.setTheme = { [weak services] level, spec in try services?.settingsWindow.setPageTheme(level: level, spec: spec) }
        provider.acceptsTheme = { [weak services] text in services?.settingsWindow.acceptsTheme(text) ?? false }
        provider.themeColors = { [weak services] in (services?.themes.catalog).map { c in c.names.compactMap { c.colors[$0] } } ?? [] }
        let registry = services.registry
        provider.sectionActions = { section in
            .array(SettingsSchema.actions(in: section).compactMap { id in
                // An action a setting turns off (Import from Browser with `browser.import.enabled` off) leaves the page.
                guard let descriptor = registry.descriptor(for: id), registry.settingOffReason(id) == nil else { return nil }
                return ["id": .string(id.rawValue), "title": .string(descriptor.title), "enabled": .bool(registry.isAvailable(id)),
                        "hint": descriptor.hint.map(JSONValue.string) ?? .null]
            })
        }
        provider.pickFolders = { [weak services] in
            guard let urls = await services?.viewers.picker.open(.init(choose: .folders, allowsMultiple: true)) else { return nil }
            let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
            return urls.map { url in
                let path = url.standardizedFileURL.path
                // Inside home: `~/…` (the schema accepts absolute or `~/` paths); home itself stays absolute.
                return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
            }
        }
        provider.themeOverrides = { GhosttyRuntime.shared.configDiagnosticsSnapshot?.colorOverrides ?? [] }
        provider.openThemeOverride = { [weak services] override in
            guard let services else { return false }
            return services.linkOpener.openFile(URL(fileURLWithPath: override.file), from: services.windows.active?.focusedPane,
                                                asText: true, at: FilePosition(line: override.line))
        }
        provider.openThemeFile = SettingsThemeFileOpener(
            cli: { [bundled = services.bundledCLI] in await bundled.resolve() }, settingsFile: { settings.file.url }, root: { settings.snapshot.root },
            beside: { [weak services] in
                // The Settings tab's pane: the focused one at the click. A window showing a top page has no visible pane
                // to open beside (a tab under it would not show), so the system opens the file there.
                guard let services, let window = services.windows.active, window.shownTopPage == nil,
                      let pane = window.focusedPane else { return { _ in false } }
                // `besideChat`: always on the right (a split, or a tab in the pane there), whatever `layout.linkPlacement`
                // says; the link rule would put it in the Settings pane itself when a pane is on its left.
                return { [weak services, weak pane] url in
                    guard let services, let pane else { return false }
                    return services.linkOpener.openFile(url, from: pane, asText: true, besideChat: true)
                }
            })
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
        SettingsHistoryPage.ops.forEach { [history = SettingsHistoryPage(daemon: services.daemon, settings: settings, writer: SettingsPageProvider.writer, personOnly: SettingsPageProvider.personOnly)] in provider.parts[$0] = history } // Undo, Redo and Reset on the daemon's settings history
        // Your own backgrounds from a link, removed or revealed (BackdropImagesPageProvider).
        let images = provider.backdropImages.map { images in
            BackdropImagesPageProvider(images: images.images, use: { [weak provider] in try await provider?.useBackdropImage($0) ?? "" },
                                       inUse: { [weak services] in services?.settings?.snapshot.backdropSelection }, settings: services.settings,
                                       pickFolder: { [weak services] in await services?.viewers.picker.open(.init(choose: .folders))?.first })
        }
        let routes = [PageRoute(prefix: "cmux.settings.slack.", provider: SlackPageProvider.live(configuration: services.cloud.configuration, auth: services.cloud.auth, identity: services.cloud.installIdentity, chief: { [weak services] in services?.home.cloudChiefs.slackChief?.id })), PageRoute(prefix: "cmux.settings.", provider: provider), PageRoute(prefix: "cmux.app.", provider: PageGestureActionProvider(page: .settings, wrapping: native, backs: provider.personBacksGesture, refusal: JoinConsentStrings.personOnly)),
                      // Agents > Chiefs: the same Chief editor routes as Home (ChiefProfilePageRelay, AgentHarnessCenter).
                      PageRoute(prefix: ChiefProfilePageRoute.prefix, provider: ChiefProfilePageRoute(owner: services.home.chief)),
                      PageRoute(prefix: ChiefBackendPageRoute.prefix, provider: services.agentHarnesses.chiefBackendPage),
                      PageRoute(prefix: WorktreeSetupPageRoute.prefix, provider: WorktreeSetupPageRoute { [weak services] in services?.machines.local.connection }),
                      PageRoute(prefix: ExtensionSettingsPageRoute.prefix, provider: ExtensionSettingsPageRoute(apps: services.apps.client) { [weak services] in services?.machines.local.connection }),
                      PageRoute(prefix: "cmux.settings.mobile.", provider: MobilePageProvider(host: services.iphone)),
                      PageRoute(prefix: ChannelsPageProvider.prefix,
                                provider: ChannelsPageProvider(updater: services.updater, daemon: { @MainActor [weak services, daemons = services.acpmuxDaemons] in
                                    // The acpmux this app starts; none in a showcase or with the mock agent host.
                                    guard let environment = services.flatMap(QuitAgents.environment) else { return nil }
                                    return (AcpmuxDaemonSummary.title, await AcpmuxDaemonSummary.current(environment, daemons: daemons).text)
                                }, machines: { [updates = services.daemonUpdates] in PageFactory.otherMachines(updates.board) },
                                // The person's Update on a machine of that row: the app's policy asks it again.
                                updateMachine: { [updates = services.daemonUpdates] id in
                                    await updates.board.update(id) { await updates.policy.retry($0) }
                                        ? nil : DaemonUpdateBoard.updateRefused
                                })),
                      PageRoute(prefix: WebUpdatesPageProvider.prefix, provider: WebUpdatesPageProvider()),
                      PageRoute(prefix: AppUpdatePageProvider.prefix, provider: AppUpdatePageProvider(updater: services.updater)), PageRoute(prefix: AppLanguageRelaunchRoute.prefix, provider: AppLanguageRelaunchRoute(updater: services.updater, app: Bundle.main.bundleURL)),
                      // Chief > Voice input: the home.voiceInput tunable (DEV and NIGHTLY).
                      PageRoute(prefix: ChiefVoiceInputPageRoute.prefix, provider: ChiefVoiceInputPageRoute()),
                      // Settings > Menus: right-click menu arrangements (cmux.json contextMenus).
                      PageRoute(prefix: ContextMenusPageProvider.prefix, provider: services.settingsWindow.contextMenusRoute),
                      // Settings > Server > This Mac on Your Tailnet: sign in and out on the app's person connection to acpmux.
                      PageRoute(prefix: SettingsTailnet.prefix, provider: SettingsTailnet(environment: { [weak services] in services.flatMap(QuitAgents.environment) }, cli: { [bundled = services.bundledCLI] in await bundled.resolve() })),
                      // Settings > Server: Restart… (the toast's confirm) and Pair (the Server panel).
                      PageRoute(prefix: ServerSettingsPageRoute.prefix, provider: ServerSettingsPageRoute(
                          confirmRestart: { [weak services] in services?.serverUpdates.confirmRestart(kind: $0, host: $1) },
                          pair: { [weak services] in services?.registry.perform("server.showPanel") }))]
            + (images.map { [PageRoute(prefix: BackdropImagesPageProvider.prefix, provider: $0)] } ?? [])
        // `appearance.surfaces.settings` colors the page, as it colored the Swift Settings view.
        let catalog = services.settingsWindow.backdropCatalog
        let dynamicResources = SettingsBackdropThumbnails(choices: catalog.catalog.choices,
                                                          currentChoices: { catalog.catalog.choices },
                                                          userImages: SettingsWindowService.userImages, museum: museumArt,
                                                          iconPNG: { [weak services] icon in
                                                              await SettingsIconAssets.png(icon, owner: services?.machines.local)
                                                          })
        guard let page = services.pageHostPool.claim(.settings, routes: routes, route: route, options: Self.settingsEngineOptions,
                                               surface: .settings,
                                               dynamicResources: dynamicResources,
                                               window: services.windows.active?.window, focus: false)
            ?? PageWebView(descriptor: .settings, routes: routes, route: route, options: Self.settingsEngineOptions,
                           surface: .settings, dynamicResources: dynamicResources) else { return nil }
        native.anchor = { [weak page] in page }
        page.onOpenExternal = { [weak services, weak page] url in
            guard let page else { return }
            if SettingsModelKeyPages.contains(url), let services {
                _ = services.linkOpener.openSignInPage(url, beside: page)
            } else {
                LinkRouter.shared.open(url, otherTarget: LinkRouter.isOtherTarget(page.externalLinkModifiers), from: page)
            }
        }
        // An image or movie dropped on Settings becomes the background (cx-t2x.8).
        page.fileDrop = PageFileDrop(accepts: { url in BackdropUserImages.isImage(url) }) { [weak provider] url in
            // task-owner: one short copy and settings write per drop; a failed one changes nothing
            Task { try? await provider?.useBackdropImage(url) }
        }
        return page
    }

    /// The routes of `page`: its namespaces to the daemon relay, `cmux.app.` to the native ops
    /// (whose confirmed ops run on the namespace relay after the sheet).
    func pageRoutes(for page: PageDescriptor) -> [PageRoute] {
        let relay = DaemonPageRelay(services: services)
        let native = AppPageNativeProvider(services: services, page: page)
        native.forward = { op, params, context in try await relay.call(op, params: params, context: context) }
        return page.namespaces.map { PageRoute(prefix: $0, provider: relay) } + [PageRoute(prefix: "cmux.app.", provider: native)]
    }

    /// Settings > Updates' row of other machines from the daemon update board: a machine that
    /// cannot update in place gets the Update button.
    static func otherMachines(_ board: DaemonUpdateBoard) -> ChannelsPageProvider.Machines? {
        guard let row = board.otherMachines else { return nil }
        return ChannelsPageProvider.Machines(title: row.title, lines: row.lines, updates: row.machines.map { $0.canUpdate ? $0.id : nil },
                                             updateLabel: DaemonUpdateBoard.updateLabel)
    }
}

extension HistoryService: HistoryPageEditing {}
