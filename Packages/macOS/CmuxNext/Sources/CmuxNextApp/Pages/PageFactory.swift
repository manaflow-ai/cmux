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
        let backups = HistoryCookieBackupsPageProvider(personOnlyMessage: { RefusalStrings.personOnlyFromPage }) { [weak services] in services?.browserHost?.driver.cookieBackups }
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
        let stash = StashPageProvider(stash: services.historyPage.stash, relay: relay, personOnlyMessage: { RefusalStrings.personOnlyFromPage }, describeError: RefusalStrings.describe)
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
    func cloudWebPage(classicOnly: Bool = false) -> PageWebView? {
        let native = AppPageNativeProvider(services: services, page: .cloud)
        let cloud = Self.cloudProvider(cloud: services.cloud, classicOnly: classicOnly ? services : nil)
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
    static func cloudProvider(cloud account: CloudService, classicOnly services: AppServices? = nil) -> CloudPageProvider {
        let classicMachineList: (@MainActor () async throws -> CmuxNextSettings.JSONValue)?
        if let classicServices = services {
            classicMachineList = { @MainActor [weak classicServices] in
                guard let services = classicServices, services.cloud.isSignedIn, services.machines.classicInventory.isClassicEntitled else {
                    return ["machines": .array([]), "revision": .string("classic-v1-empty")]
                }
                let vms = try await CloudClassicVMs(auth: services.cloud.auth, configuration: account.configuration).list()
                let team = services.cloud.auth.teamID ?? "classic"
                let creator = services.cloud.auth.user?.id ?? "classic"
                let machines: [CmuxNextSettings.JSONValue] = vms.map { vm in
                    let status: String
                    switch vm.stage.lowercased() {
                    case "paused", "stopped": status = "paused"
                    case "ready", "running", "busy": status = "running"
                    case "starting", "resuming", "creating", "provisioning": status = "starting"
                    default: status = vm.status.lowercased() == "failed" ? "failed" : "unknown"
                    }
                    return [
                        "id": .string(vm.id), "team": .string(team), "creator": .string(creator),
                        "name": .string(vm.name), "size": ["memory_mb": .number(16_384), "disk_gb": .number(64), "vcpu": .number(8)],
                        "status": .string(status), "image": ["id": .string("classic"), "daemon_version": .null],
                        "host": .null, "classic": .bool(true), "created_at": .number(0), "last_active_at": .null,
                        "idle_policy": ["idle_seconds": .number(1_800)], "error": .null,
                        "hourly_rate_usd": .null, "paused_hourly_rate_usd": .null, "running_since": .null,
                        "provider": .string("classic"), "revision": .string("classic-v1-\(vm.id)")
                    ]
                }
                return ["machines": .array(machines), "revision": .string("classic-v1")]
            }
        } else {
            classicMachineList = nil
        }
        return CloudPageProvider(op: account.appOps,
                          signIn: { [weak account] in await account?.auth.signIn() ?? false },
                          signOut: { [weak account] in await account?.signOut() },
                          account: { [weak account] in
                              CloudPageProvider.accountValue(signedIn: account?.isSignedIn ?? false, user: account?.auth.user?.id,
                                                             team: account?.auth.teamID, signInBackend: account?.configuration.signInBackendLine)
                          }, classicMachineList: classicMachineList)
    }

    /// Settings' engine options: WebKit, so an open claims the pool's painted spare (``PageWebKitReason/pooledInstantOpen``).
    static let settingsEngineOptions = PageEngineOptions(requiresWebKit: .pooledInstantOpen)

    /// The React Settings page (R82) on `route` (`#/settings/<section>?focus=<key>`). Its namespace
    /// goes to `SettingsPageProvider` (interim owner; the daemon relay once the config actor
    /// serves `settings.*`), `cmux.app.` to the native ops.
    func settingsPage(route: String?) -> PageWebView? {
        guard let (provider, native, routes, dynamicResources) = makeSettingsPageParts() else { return nil }
        guard let page = services.pageHostPool.claim(.settings, routes: routes, route: route,
                                                      options: Self.settingsEngineOptions,
                                                      surface: .settings,
                                                      dynamicResources: dynamicResources,
                                                      window: services.windows.active?.window, focus: false)
            ?? PageWebView(descriptor: .settings, routes: routes, route: route, options: Self.settingsEngineOptions,
                           surface: .settings, dynamicResources: dynamicResources) else { return nil }
        native.anchor = { [weak page] in page }
        page.onOpenExternal = { [weak services, weak page] (url: URL) in
            guard let page else { return }
            if SettingsModelKeyPages.contains(url), let services {
                _ = DefaultBrowserSignIn.open(url) { services.linkOpener.openSignInPage(url, beside: page) }
            } else {
                LinkRouter.shared.open(url, modifiers: page.externalLinkModifiers, from: page)
            }
        }
        // An image or movie dropped on Settings becomes the background (cx-t2x.8).
        page.fileDrop = PageFileDrop(accepts: { url in BackdropUserImages.isImage(url) }) { [weak provider] url in
            // task-owner: one short copy and settings write per drop; a failed one changes nothing
            Task { try? await provider?.useBackdropImage(url) }
        }
        return page
    }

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
