import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
import CmuxNextBrowser
import CmuxNextCookieImport
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextImportCards
import CmuxNextImportSuggestions
import CmuxNextOnboarding
import CmuxNextPalette

/// Import and default-app actions. Import from Browser and Make cmux Yours (on the current settings; Skip restores them) open
/// the tool window (`OnboardingService`); Make cmux the Default Terminal asks macOS directly
/// for each handler; Make cmux the Default Browser asks macOS directly
/// (macOS shows its confirmation); Import Workspaces from Classic cmux opens
/// classic's last saved session.
enum OnboardingHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        registry.bindEffect("home.showSetup") { _ in
            services.onboarding.showSetupModal()
            return .done
        }
        registry.bind("importFromBrowser", run: { _ in services.onboarding.show(step: .importData) }); registry.bindEffect("home.makeItYours") { _ in services.onboarding.show(step: .makeItYours); return .done }
        services.palette.sources.extraProviders.append(AsyncPaletteProvider(id: "onboarding.immersive", showsItemsForEmptyQuery: false) { [weak services] in
            guard let services else { return [] }
            var item = PaletteItem(id: "onboarding.immersive", title: "Immersive Onboarding", symbol: "map", section: RegistryPaletteProvider.section(for: .window),
                keywords: ["onboarding", "immersive", "welcome", "tour", "intro", "replay", "getting started", "first run", "splash"],
                primary: PaletteCommand(id: "run", title: "Immersive Onboarding", symbol: "return", effect: .perform { [weak services] in services?.onboarding.showImmersiveOnboarding() }),
                frecencyKey: "onboarding.immersive")
            item.aliases = ["replay immersive onboarding", "start immersive onboarding", "welcome tour", "onboarding tour"]
            return [item]
        })
        BrowserImportGate(host: services).install(into: registry) { BrowserImportOfferStrings.turnedOff }
        registry.bind("browserProfile.removeImportedData", run: { invocation in
            let record = try context.browserProfile(invocation), sync = services.onboarding.historySync
            Task {  // task-owner: one removal the person asked for; the toast reports it, or that it failed
                let counts = try? await sync.removeImported(profile: record.id, bookmarks: services.importedBookmarkSink)
                BrowserFileImport.toast(services, id: "browser-import-removed", counts.removalText(profile: record.name))
            }
        })
        // No path argument: only the person's own pick in the open panel brings passwords in.
        registry.bind("password.importCSV", run: { invocation in
            try PasswordCSVFiles(services: services).chooseImport(profile: BookmarkResolver(services: services).profile(invocation))
        })
        registry.bind("browser.importFromFiles", run: { invocation in
            BrowserFileImport(services: services).run(profile: BookmarkResolver(services: services).profile(invocation))
        })
        // Cookies of one browser profile, for the CLI and agents: an agent's run asks the person, whose own click alone allows.
        let cef = services.cache.cef
        let cookieImports = CookieImportService(host: CookieImportHost(
            requester: { invocation in
                let agentTabs = services.agentTabs
                let tabs = services.daemon.store.workspaces.flatMap { workspace in
                    workspace.screens.flatMap(\.panes).flatMap(\.tabs).map { tab in
                        CookieImportCandidate(tabID: tab.id, title: tab.displayTitle, workspace: workspace.displayName,
                                              agentSession: agentTabs.sessions[agentTabs.tabKey(tab.id, machine: services.daemon.machineID)] ?? tab.agentSession?.session,
                                              terminalIDs: [tab.terminalID?.rawValue, tab.terminalResourceID?.rawValue].compactMap(\.self),
                                              isHomeChat: tab.isHomeDockPage && workspace.kind == "home")
                    }
                }
                // The caller's acpmux session, by id (O(1)): its title and latest reply.
                return CookieImportRequester(invocation, among: tabs) { services.agentLanes.lane($0).map { ($0.title, $0.preview) } }
            },
            target: { invocation in
                let id = BookmarkResolver(services: services).profile(invocation)
                return (id, services.browserProfiles.record(id)?.name ?? id)
            },
            window: { services.windows.active?.window ?? NSApp.mainWindow ?? NSApp.windows.first(where: \.isVisible) },
            reveal: { tab in _ = registry.perform("tab.focus", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: tab), origin: .user)) },
            track: { registry.track($0) }, imported: { services.onboarding.browserImportOffer.importFinished($0) },
            destination: ChromiumCookieDestination { writes, profile in try await cef.importCookies(writes, into: profile) }, isPersonEvent: services.personInput.isPerson, dispatchingEvent: { [inputDispatch = services.inputDispatch] in inputDispatch.event }))
        registry.bind("browser.importCookies", run: { invocation in try cookieImports.run(invocation) })
        // Brings the Import Cookies banner back (Don't Show Again undone) and shows it; it imports nothing.
        registry.bindEffect("browser.showCookieImportBanner", effect: { _ in services.onboarding.browserImportOffer.showNow(); return .done })
        // Import suggestion cards (Settings › Import only): the same import run as the window's.
        ImportSuggestionsCenter.shared.bind(into: registry, host: importCardsHost(services))
        // Every entrypoint previews the exact snapshot and waits for the
        // person's answer before any browser, SSH host or agent is restored.
        registry.bind("workspace.importClassic", run: { _ in
            let window = NSApp.keyWindow ?? NSApp.mainWindow
            registry.track(Task { @MainActor in
                do {
                    _ = try await importClassic(services, in: window)
                    return nil
                } catch {
                    return ActionWorkFailure(log: "import-classic: \(error)", reason: PlainErrorText.words(error))
                }
            })
        })
        registry.bind("palette.makeDefaultTerminal", run: { _ in
            let apps = services.onboarding.defaultApps
            registry.track(Task { @MainActor in
                do {
                    for claim in DefaultHandlerClaim.terminalClaims where !apps.isClaimed(claim) { try await apps.claim(claim) }
                    return nil
                } catch {
                    return (error as? CocoaError)?.code == .userCancelled ? nil : ActionWorkFailure("make-default-terminal", error)
                }
            })
        })
        registry.bind("palette.makeDefaultBrowser", run: { _ in
            let apps = services.onboarding.defaultApps
            registry.track(Task { @MainActor in
                do {
                    try await apps.claim(.webBrowser)
                    return nil
                } catch {
                    // A refusal in the system prompt is not a failure.
                    return (error as? CocoaError)?.code == .userCancelled ? nil : ActionWorkFailure("make-default-browser", error)
                }
            })
        })
    }

    /// What the import cards run through the App: the Import from Browser window's import run,
    /// Import Workspaces from Classic cmux and Move this Mac to AutoCloud.
    static func importCardsHost(_ services: AppServices) -> ImportCardsHost {
        ImportCardsHost(
            runImport: { plan, keys, progress in try await AppOnboardingServices(owner: services.onboarding).runImport(plan, keys: keys, progress: progress) },
            importedProfiles: { Set(await services.onboarding.importStore.sources().map(\.sourceKey)) },
            openSettings: { route in try? services.settingsWindow.show(section: nil, route: route) },
            importClassic: { progress in try await importClassic(services, in: nil, progress: progress)?.opened },
            classicAvailability: {
                guard let reply = try? await AppOnboardingServices(owner: services.onboarding).classicImportClient().probe(.manual), reply.available else { return .unavailable }
                return reply.alreadyImported ? .alreadyImported : .available
            }, cli: { [bundled = services.bundledCLI] in await bundled.resolve() },
            prepareBrowserSource: { browser in let access = BrowserFolderAccess(); if await access.awaiting().contains(browser), !(await access.request(browser)) { return .failed(.declined) }; return await access.detect().first(where: { $0.browser == browser }).map(ImportCardsHost.BrowserSourcePreparation.ready) ?? .failed(.sourceGone) }, modalHost: .design)
    }

    /// Import Workspaces from Classic cmux as every entrypoint runs it (the action, the cmux
    /// Classic card): the import with its preview, then its toast in `window` (the key window
    /// when nil). Returns what it did, nil when the person declined the preview.
    static func importClassic(_ services: AppServices, in window: NSWindow?,
                              progress: (@MainActor (Double) -> Void)? = nil) async throws -> ClassicImportSummary? {
        do {
            guard let summary = try await AppOnboardingServices(owner: services.onboarding).importClassicSessions(progress: progress) else {
                return nil
            }
            let notice = ClassicImportStrings.notice(summary)
            services.onboarding.classicImportNotice = notice
            ClassicImportStrings.toast(notice, in: window)
            return summary
        } catch {
            services.onboarding.classicImportNotice = ClassicImportStrings.failure(error)
            ClassicImportStrings.toast(ClassicImportStrings.failure(error), in: window)
            throw error
        }
    }
}

enum ClassicImportStrings {
    /// A persistent working notice shown while a launch restores Classic workspaces. The final
    /// result replaces it when the run finishes.
    static func restoringProgress(_ update: ClassicImportProgress) -> String {
        let percent = Int((update.fraction * 100).rounded())
        return String(format: String(localized: "classicImport.toast.restoringProgress", defaultValue: "Restoring Classic workspaces… %d of %d (%d%%)", bundle: .module.inAppLanguage), update.handled, update.total, percent)
    }

    static var restoring: String {
        String(localized: "classicImport.toast.restoring",
               defaultValue: "Restoring workspaces from classic cmux…", bundle: .module.inAppLanguage)
    }

    @MainActor static func restoringToast(in window: NSWindow?, progress: ClassicImportProgress? = nil) -> ClassicRestoreProgressHandle? {
        guard let host = window ?? NSApp.keyWindow ?? NSApp.mainWindow else { return nil }
        let handle = ClassicRestoreProgressHandle(host: host)
        handle.update(progress ?? ClassicImportProgress(fraction: 0, handled: 0, total: 0))
        handle.show()
        return handle
    }

    /// The classic app that saves under `bundle` (a classic bundle id), as its Dock names it.
    static func appName(_ bundle: String) -> String { ClassicImportPreviewStrings.appName(bundle) }
    /// The first launch's toast when the classic app named `app` is open, so nothing came over.
    static func classicOpen(_ app: String) -> String {
        let format = String(localized: "classicImport.toast.classicOpen",
                            defaultValue: "%@ (classic) is open, so its workspaces weren’t imported. Quit it and reopen this app, or import them from Settings › Import.",
                            bundle: .module.inAppLanguage)
        return String(format: format, app)
    }
    static var imported: String { String(localized: "classicImport.toast.imported", defaultValue: "Workspaces from classic cmux are open.", bundle: .module.inAppLanguage) }
    /// `imported` when the person's own workspaces were already in the sidebar: classic's went below them.
    static var importedBelow: String { String(localized: "classicImport.toast.importedBelow", defaultValue: "Workspaces from classic cmux were added at the bottom of the sidebar.", bundle: .module.inAppLanguage) }
    static var allHere: String { String(localized: "classicImport.toast.allHere", defaultValue: "Every workspace from classic cmux is already open here.", bundle: .module.inAppLanguage) }
    static var nothingSaved: String { String(localized: "classicImport.toast.none", defaultValue: "Classic cmux has no saved workspaces to import.", bundle: .module.inAppLanguage) }
    static var settingsComplete: String { String(localized: "classicImport.toast.settingsComplete", defaultValue: "Classic settings import complete.", bundle: .module.inAppLanguage) }
    static var failed: String { String(localized: "classicImport.toast.failed", defaultValue: "Couldn’t import workspaces from classic cmux.", bundle: .module.inAppLanguage) }
    /// `failed`, or only the settings when the workspaces came over.
    static func failure(_ error: any Error) -> String { error is ClassicSettingsNotImported ? ImportSuggestionStrings.offerFailed("cmux Classic") : failed }
    static var cloudVMsStay: String {
        String(localized: "classicImport.toast.cloudVMsStay",
               defaultValue: "Cloud VM workspaces stay in classic cmux; cmux-next can’t open them yet.", bundle: .module.inAppLanguage)
    }
    static var sshStays: String {
        String(localized: "classicImport.toast.sshStays",
               defaultValue: "SSH workspaces whose host didn’t connect stay in classic cmux.", bundle: .module.inAppLanguage)
    }
    static var sshScrollbackStays: String {
        String(localized: "classicImport.toast.sshScrollbackStays",
               defaultValue: "SSH terminals open without their old scrollback.", bundle: .module.inAppLanguage)
    }
    static var tabsStay: String {
        String(localized: "classicImport.toast.tabsStay",
               defaultValue: "Markdown and file preview tabs stay in classic cmux.", bundle: .module.inAppLanguage)
    }

    /// What opened, then what stayed in classic and why.
    static func notice(_ summary: ClassicImportSummary) -> String {
        if summary.settingsOnly { return settingsComplete }
        let stayed = (summary.leftCloudVMs ? [cloudVMsStay] : []) + (summary.leftSSH ? [sshStays] : [])
            + (summary.leftSSHScrollback ? [sshScrollbackStays] : []) + (summary.leftTabs ? [tabsStay] : [])
        if summary.opened > 0 {
            return ([summary.besideOwn ? importedBelow : imported] + stayed).joined(separator: " ")
        }
        if !stayed.isEmpty { return stayed.joined(separator: " ") }
        return summary.alreadyHere > 0 ? allHere : nothingSaved
    }

    @MainActor static func toast(_ message: String, in window: NSWindow?, importAgain: (() -> Void)? = nil) {
        guard let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        CmuxToastCenter.shared.show(ClassicImportPreview.toast(message, withAction: importAgain != nil), in: window).onAction = importAgain
    }
}

/// A centered, non-interactive progress overlay shown while the one-time Classic restore is running.
/// It deliberately lives above the app window so a slow import never looks like a blank or hung launch.
@MainActor
final class ClassicRestoreProgressHandle: NSObject {
    let panel: NSPanel
    let label: ThemedLabel
    private let progress: NSProgressIndicator
    let dismissButton: ThemedBezelButton
    private weak var host: NSWindow?

    init(host: NSWindow) {
        self.host = host
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 118),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        label = ThemedLabel(labelWithString: ClassicImportStrings.restoring)
        progress = NSProgressIndicator()
        dismissButton = ThemedBezelButton(title: String(localized: "common.dismiss", defaultValue: "Dismiss", bundle: .module.inAppLanguage), target: nil, action: nil)
        super.init()
        host.themeScope.adopt(panel)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .transient, .ignoresCycle]

        let body = NSView(frame: .zero)
        let surface = Glass.makeOverlayPanel(content: body, cornerRadius: Metrics.buttonContainer(padding: 22).outerRadius, tone: .neutralGlass(.transient))
        surface.translatesAutoresizingMaskIntoConstraints = true
        surface.frame = NSRect(origin: .zero, size: panel.frame.size)
        surface.autoresizingMask = [.width, .height]
        panel.contentView = surface

        label.font = Typography.bodyEmphasized
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        progress.style = .bar
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.controlSize = .regular
        progress.translatesAutoresizingMaskIntoConstraints = false

        dismissButton.controlSize = .small
        dismissButton.target = self
        dismissButton.action = #selector(dismissFromUser)
        dismissButton.translatesAutoresizingMaskIntoConstraints = false

        body.addSubview(label)
        body.addSubview(progress)
        body.addSubview(dismissButton)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 22),
            label.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -22),
            label.topAnchor.constraint(equalTo: body.topAnchor, constant: 22),
            progress.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 22),
            progress.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -12),
            progress.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 16),
            progress.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -22),
            dismissButton.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -22),
            dismissButton.centerYAnchor.constraint(equalTo: progress.centerYAnchor)
        ])
    }

    func show() {
        guard let host else { return }
        if panel.parent != host { host.addChildWindow(panel, ordered: .above) }
        let frame = host.frame
        panel.setFrameOrigin(
            NSPoint(
                x: frame.midX - panel.frame.width / 2,
                y: frame.midY - panel.frame.height / 2
            )
        )
        panel.orderFrontRegardless()
    }

    func update(_ update: ClassicImportProgress) {
        let clamped = min(max(update.fraction, 0), 1)
        progress.doubleValue = clamped
        label.stringValue = ClassicImportStrings.restoringProgress(update)
    }

    func dismiss() {
        panel.orderOut(nil)
        host?.removeChildWindow(panel)
    }

    @objc private func dismissFromUser() { dismiss() }
}
