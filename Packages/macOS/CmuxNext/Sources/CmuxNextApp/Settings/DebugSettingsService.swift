import AppKit
import CmuxNextAccounts
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextAgentPane
import CmuxNextApps
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextChiefViews
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDebugSettings
import CmuxNextDaemonRecovery
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextFloating
import CmuxNextGitHubViewer
import CmuxNextHistory
import CmuxNextHomeModel
import CmuxNextHostPressureTunables
import CmuxNextIcons
import CmuxNextLayout
import CmuxNextMacScreen
import CmuxNextOnboarding
import CmuxNextPages
import CmuxNextPalette
import CmuxNextServer
import CmuxNextSettings
import CmuxNextSettingsWindow
import CmuxNextSidebar
import CmuxNextTabs
import CmuxNextWorkspaceNaming
import Foundation

/// Every tunable the app declares, by module. One list, so the window, the
/// store's validation and the exports agree.
enum TunableCatalog {
    static var all: [TunableDescriptor] {
        // The Chief view gallery's toggle (its own line, so the busy list below merges cleanly).
        ChiefViewsPage.tunables +
        DesignTunables.all + InTreePages.all + [IconFamily.tunable.descriptor] + LayoutTunables.all + TabTunables.all + SidebarTunables.all + DragTunables.all + BrowserChromeTuning.descriptors
            + [AgentPaneTunables.sessionInfo.descriptor]
            + AgentActivityTunables.all + AppsTunables.all + PageTunables.all + AgentPaneTunables.all + PaletteTunables.all + ServerTunables.all + DaemonTunables.all
            + SettingsPresentation.tunables + NewTabTunables.all + WhatsNewTunables.all + WorkspaceAutoNameTunables.all + QuickComposerTunables.all + HomeTunables.all + HomeTunables.headerPanels + HomeTunables.messagingControls + [SidebarToggleIcon.tunable.descriptor] + BrowserPageTunables.all + AccountTunables.all + GitHubViewerTunables.all
            + TitlebarHistoryTunables.all
            + HangFileTunables.all + FocusLogTunables.all + HostPressureTunables.all + BrowserHostTunables.all + MacScreenTunables.all + VariantSwitch.all.map(\.descriptor)
    }
}

/// Owns Debug Settings (DEV and NIGHTLY builds, `DevTools`): activates the
/// tunable store at launch with this build's override file, and opens it
/// (palette "Open Debug Settings", `action.run openDebugSettings`,
/// `debug.tunables`) as an internal page tab, or as its own window like
/// Settings (`settings.presentation`). In Release and RC nothing here runs:
/// the store stays inert, so every tunable keeps its code default and no
/// file is read.
@MainActor
final class DebugSettingsService: InternalPageProvider {
    unowned let services: AppServices
    private var controller: DebugSettingsWindowController?
    private var sharedModel: DebugSettingsModel?
    /// The React page of the window and of each tab (by key), closed (``PageWebView/close()``)
    /// with its window or tab. Only that close ends the page's subscriptions: the router's event
    /// handler holds the ``DebugSettingsPageProvider``, so a page left open keeps following the
    /// hang files and rebuilding its state for a page nobody shows.
    private var windowPage: PageWebView?
    private var tabPages: [String: PageWebView] = [:]
    /// Where overrides persist (nil before launch or without dev tools).
    private(set) var fileURL: URL?
    /// Values Debug Settings asks the app to pass to child daemons explicitly.
    private(set) var devKnobsChildEnvironment: [String: String] = [:]

    #if DEBUG
    /// Dev knobs (a Debug compile only: DEV builds), beside this build's Debug Settings file.
    private(set) lazy var devKnobs = DevKnobsService(host: self)
    #endif

    /// Scratch override for tests, like `CMUX_NEXT_CONFIG_FILE`.
    nonisolated static let fileOverrideKey = "CMUX_NEXT_DEBUG_TUNABLES_FILE"

    init(services: AppServices) {
        self.services = services
    }

    var isAvailable: Bool { DevTools.isEnabled }
    var model: DebugSettingsModel? { sharedModel }
    var window: NSWindow? {
        controller?.window ?? services.pages.window(showing: .debugSettings, windows: services.windows.controllers)?.window
    }

    /// Reads `debug-tunables.json` off the main thread at launch (DEV and NIGHTLY only).
    nonisolated static func startLaunchRead(launch: LaunchIdentity, environment: [String: String] = ProcessInfo.processInfo.environment, devTools: Bool = DevTools.isEnabled) -> Task<TunableStore.LaunchRead?, Never> {
        TunableStore.startLaunchRead(enabled: devTools, resolve: { Self.fileURL(environment: environment, tag: launch.tag, bundleID: launch.bundleID, build: launch.build) },
                                     prepare: { ClassicFolderItemsMove().moveDebugTunables(to: $0, tag: launch.tag, bundleID: launch.bundleID) })
    }

    /// Registers the catalog and activates the store before any window lays out (dev tools only).
    func start(launch preloaded: TunableStore.LaunchRead? = nil, store: TunableStore = .shared, applyProcessSideEffects: Bool = true) {
        guard isAvailable else { return InTreePages.shared.latch(fileOverride: InTreePages.launchFileOverride(devTools: false, file: nil)) }
        store.register(TunableCatalog.all); AgentPaneTunables.registerRenames(store)
        let launch = services.environment.launch
        let url = preloaded?.fileURL ?? Self.fileURL(environment: ProcessInfo.processInfo.environment, tag: launch.tag, bundleID: launch.bundleID, build: launch.build)
        if preloaded == nil { ClassicFolderItemsMove().moveDebugTunables(to: url, tag: launch.tag, bundleID: launch.bundleID) }
        fileURL = url; if let preloaded { store.activate(launch: preloaded) } else { store.activate(file: url) }
        guard applyProcessSideEffects else { return }
        services.cloud.auth.signInWindow = { .init(rawValue: AccountTunables.signInWindow.value.rawValue) ?? .automatic }
        IconPack.useOverlay((preloaded != nil ? IconFamily.tunable.value(in: store) : Self.launchIconFamily(url)).overlay)
        InTreePages.shared.latch(fileOverride: InTreePages.launchFileOverride(devTools: true, file: url))
        #if DEBUG
        devKnobs.start() // applied at launch, so a relaunch keeps them
        #endif
    }

    /// Debug Settings `icons.family` as the override file holds it at launch (`pack` without one).
    nonisolated static func launchIconFamily(_ url: URL?) -> IconFamily {
        // concurrency-allow: one small Debug Settings file, read once at launch before the first icon draws
        guard let url, let data = try? Data(contentsOf: url) else { return .pack }
        return (TunableFile.decode(data)[IconFamily.tunable.key] as? String).flatMap(IconFamily.init(rawValue:)) ?? .pack
    }

    /// `~/Library/Application Support/cmux-next/<tag or channel>/debug-tunables.json`
    /// (``ClassicFolderItemsMove/debugTunables(tag:bundleID:)``, moved once at ``start()``) for a build
    /// that keeps its app names (``BuildIdentity/keepsAppNames``), the folder of its daemon state
    /// under `cmux-next` for every other build, so no build reads another's tunables (per-build
    /// isolation S5, cx-is1kf.6); or the `CMUX_NEXT_DEBUG_TUNABLES_FILE` override.
    nonisolated static func fileURL(environment: [String: String], tag: String?, bundleID: String?,
                                    build: BuildIdentity? = nil,
                                    home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let path = environment[fileOverrideKey]?.trimmingCharacters(in: .whitespaces), !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        let next = DaemonLauncher.nextSupport(home.appending(path: "Library/Application Support"))
        if let build, !build.keepsAppNames, let state = build.daemonStateDirectory(appSupport: next) {
            return state.deletingLastPathComponent().appending(path: "debug-tunables.json")
        }
        return next.appending(path: ClassicFolderItemsMove.debugTunables(tag: tag, bundleID: bundleID))
    }

    /// Opens (or brings back) the window. Throws when this build has no
    /// developer tools.
    func show(query: String? = nil, selection: DebugSettingsSelection? = nil, focus: Bool = true) throws {
        guard isAvailable else { throw ActionFailure(message: RefusalStrings.debugSettingsUnavailable) }
        let model = sharedModel ?? DebugSettingsModel(store: TunableStore.shared, descriptors: TunableCatalog.all)
        sharedModel = model
        if SettingsPresentation.tunable.value == .pane, let window = services.windows.active {
            if let query { model.query = query }
            if let selection { model.selection = selection }
            DebugSettingsModel.followTheme(window.themeScope)
            if services.pages.show(.debugSettings, in: window, focus: focus) != nil { return }
        }
        if controller == nil {
            let page = webPage(model: model)
            windowPage = page
            let controller = DebugSettingsWindowController(model: model, content: page,
                                                           onFind: page.map { page in { _ = page.send(command: "focusSearch") } },
                                                           activeLook: services.activeLook)
            controller.onClose = { [weak self] in
                guard let self else { return }
                windowPage?.close()
                windowPage = nil
                self.controller = nil
                dropModelWhenUnused()
            }
            self.controller = controller
        }
        controller?.setThemeScope(services.windows.active?.themeScope ?? .app)
        controller?.present(query: query, selection: selection)
    }

    /// Closes the window and every Debug Settings tab.
    func close() {
        controller?.window?.performClose(nil)
        for key in services.pages.keys(of: .debugSettings) {
            guard let pane = services.paneController(showingTab: key), let id = services.pages.stripID(showing: key, in: pane) else { continue }
            pane.close([id])
        }
    }

    private func dropModelWhenUnused() {
        guard controller == nil, !services.pageIsOpen(.debugSettings) else { return }
        #if DEBUG
        guard !devKnobs.isHUDShown else { return }
        #endif
        sharedModel = nil
    }

    // MARK: InternalPageProvider

    var page: InternalPageID { .debugSettings }
    var title: String { DebugSettingsModel.paneTitle }
    var symbol: String { "slider.horizontal.3" }

    func makeView(for key: String, in window: WindowController?) -> NSView {
        let model = sharedModel ?? DebugSettingsModel(store: TunableStore.shared, descriptors: TunableCatalog.all)
        sharedModel = model
        if let page = webPage(model: model) {
            tabPages.updateValue(page, forKey: key)?.close() // called once per tab; a replaced page is no tab's view
            DebugSettingsModel.followTheme(window?.themeScope ?? .app)
            return page
        }
        return model.makePaneView(scope: window?.themeScope ?? .app)
    }

    /// The React page over `model`, or nil when the page cannot be made (the SwiftUI view then).
    /// Its own window has a standard title bar (`DebugSettingsWindowController`), so the page needs
    /// no title bar inset.
    private func webPage(model: DebugSettingsModel) -> PageWebView? {
        #if DEBUG
        let provider = DebugSettingsPageProvider(model: model, hangs: services.quit.watchdog?.episodes, view: .page, knobs: devKnobs)
        #else
        let provider = DebugSettingsPageProvider(model: model, hangs: services.quit.watchdog?.episodes)
        #endif
        return webPage(provider)
    }

    private func webPage(_ provider: DebugSettingsPageProvider) -> PageWebView? {
        let native = AppPageNativeProvider(services: services, page: .debugSettings)
        var routes = [PageRoute(prefix: "cmux.debug.tunables.", provider: provider), PageRoute(prefix: "cmux.app.", provider: native)]
        #if DEBUG
        routes.append(PageRoute(prefix: DebugSettingsPageProvider.knobsPrefix, provider: provider))
        #endif
        guard let page = PageWebView(descriptor: .debugSettings, routes: routes) else { return nil }
        native.anchor = { [weak page] in page }
        return page
    }

    func tabClosed(_ key: String) {
        tabPages.removeValue(forKey: key)?.close()
        dropModelWhenUnused()
    }
}

#if DEBUG
extension DebugSettingsService: DevKnobsHost {
    var debugTunablesFile: URL? { fileURL }
    var devKnobsDaemon: DaemonService { services.daemon }
    var devKnobsFeatureFlags: CmuxFeatureFlagsStore { services.featureFlags }
    var devKnobsAppSocket: String? { services.environment.launch.socketPath }
    func showDevKnobs() { try? show(selection: DebugSettingsSelection(id: "dev-knobs")) }
    func addPaletteProvider(_ provider: any PaletteProvider) { services.palette.sources.extraProviders.append(provider) }
    func setDevKnobsChildEnvironment(_ values: [String: String]) { devKnobsChildEnvironment.merge(values) { _, new in new } }

    /// The page in `view` with the dev knobs, over the shared model (the HUD's page).
    func makeDebugSettingsPage(view: DebugSettingsPageProvider.View) -> PageWebView? {
        let model = sharedModel ?? DebugSettingsModel(store: TunableStore.shared, descriptors: TunableCatalog.all)
        sharedModel = model
        return webPage(DebugSettingsPageProvider(model: model, hangs: services.quit.watchdog?.episodes, view: view, knobs: devKnobs))
    }
}
#endif
