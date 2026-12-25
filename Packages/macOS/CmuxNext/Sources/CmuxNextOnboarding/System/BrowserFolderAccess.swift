public import AppKit
public import CmuxNextBrowserImport
import CmuxNextDesign

/// Import from Browser's folder grants for the app: detection that reads only
/// granted folders, the open panel that asks for one, and the scope around an
/// import run.
@MainActor
public final class BrowserFolderAccess {
    private let environment: ImportEnvironment
    private let store: any BrowserFolderGrantStore

    public init(environment: ImportEnvironment = .live { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
                store: any BrowserFolderGrantStore = UserDefaultsBrowserFolderGrantStore()) {
        self.environment = environment
        self.store = store
    }

    private var grants: BrowserFolderGrants { BrowserFolderGrants(environment: environment, store: store) }

    public func detect() async -> [BrowserSource] {
        let grants = grants
        // The scan runs detached; cancelling the caller cancels it too, so it stops between browsers.
        let scan = Task.detached { grants.detect() }
        return await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
    }

    public func awaiting() async -> [ImportBrowser] {
        let grants = grants
        let scan = Task.detached { grants.awaiting() }
        return await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
    }

    public func folder(_ browser: ImportBrowser) -> URL? { grants.folder(browser) }

    /// Configures `panel` for `browser`'s data folder without setting `NSWindow.identifier`.
    /// Setting `panel.identifier` makes AppKit persist `<identifier> - NSOSPLastRootDirectory` in
    /// UserDefaults and restore the previous browser's folder (e.g. Google Chrome) over
    /// `directoryURL` on every subsequent browser request.
    static func configurePanel(_ panel: NSOpenPanel, for browser: ImportBrowser, folder: URL) {
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.identifier = nil
        // macOS can keep the window's own "open-panel" identifier even after
        // setAccessibilityIdentifier. Keep the same stable target on its content.
        let identifier = "cmux.browserImport.folderAccess"
        panel.setAccessibilityIdentifier(identifier)
        panel.contentView?.setAccessibilityIdentifier(identifier)
        panel.directoryURL = URL(fileURLWithPath: folder.path, isDirectory: true)
        panel.prompt = OnboardingStrings.accessPanelPrompt
        panel.message = OnboardingStrings.accessPanelMessage(browser.displayName)
    }

    /// The open panel at `browser`'s data folder, prompt Allow Access; only
    /// that folder is accepted and kept (`BrowserFolderGrants`).
    public func request(_ browser: ImportBrowser) async -> Bool {
        let grants = grants
        UserDefaults.standard.removeObject(forKey: "cmux.browserImport.folderAccess - NSOSPLastRootDirectory")
        let panel = NSOpenPanel()
        Self.configurePanel(panel, for: browser, folder: grants.folder(browser))
        let response: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.styleMask.contains(.titled) {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        guard response == .OK, let picked = panel.url else { return false }
        return (try? grants.grant(picked, for: browser)) != nil
    }

    /// Keep in Sync over `store`, reading through the same folder grants as an import. Imported cookies
    /// are kept in sync into `cookies` (``ImportCookieSync``, its state beside the store's); `stopped`
    /// says once that a browser's cookies stopped syncing.
    public func historySync(store: ImportedDataStore, reader: BrowserDataReader, cookies: any CookieDestination,
                            stopped: @escaping ImportCookieSync.Stopped, deliver: @escaping ImportHistorySync.Deliver) -> ImportHistorySync {
        let cookieSync = ImportCookieSync(store: store, grants: grants, destination: cookies, keys: SafeStorageKeys().live(),
                                          stateDirectory: store.directory.appending(path: "cookie-sync", directoryHint: .isDirectory), stopped: stopped)
        return ImportHistorySync(store: store, grants: grants, reader: reader, cookies: cookieSync, deliver: deliver)
    }

    /// Puts the granted folders of the plan's browsers in scope; call the
    /// returned closure when the run ends.
    public func access(_ plan: ImportPlan) -> () -> Void {
        let grants = grants
        let scoped = Set(plan.items.map(\.profile.browser)).compactMap(grants.grantedFolder)
            .filter { $0.startAccessingSecurityScopedResource() }
        return { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
    }
}
