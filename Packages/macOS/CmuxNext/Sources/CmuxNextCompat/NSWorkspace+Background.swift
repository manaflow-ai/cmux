#if canImport(AppKit)
public import AppKit

/// Opening a URL or revealing a file without the main thread waiting (cx-050n).
///
/// `NSWorkspace.open(_:)` and `activateFileViewerSelecting(_:)` make synchronous LaunchServices
/// and Finder calls. On a busy or slow system the main thread waited in
/// `_sandbox_extension_issue` long enough for the main-thread watchdog to fire
/// (`browser.downloads.showFolder` in the socket action sweep). These run the calls on a global
/// dispatch queue instead (not the cooperative pool, whose threads must not block). CmuxNext opens and reveals only through them
/// (scripts/cmux-next/check-concurrency.sh enforces it).
///
/// In a test process none of them reaches another app (``ExternalOpens``).
extension NSWorkspace {
    /// Opens `url` in its default app; `completion` runs on the main actor with whether it opened.
    public func openInBackground(_ url: URL, completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        if ExternalOpens.refusedHere {
            ExternalOpens.sayRefused("open", url)
            guard let completion else { return }
            // task-owner: one main-actor hop to report the refused open; nothing to cancel
            Task { @MainActor in completion(false) }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // The only sanctioned synchronous open (check-concurrency: workspace opens).
            let opened = NSWorkspace.shared.open(url)
            guard let completion else { return }
            // task-owner: one main-actor hop to report the open; nothing to cancel
            Task { @MainActor in completion(opened) }
        }
    }

    /// Opens `url` in its default app and brings that app to the front: for an open the person
    /// asked for (Sign In), where a page that appears behind cmux reads as a click that did
    /// nothing. Call it from the click, while cmux is active. The open is asynchronous (it never
    /// waits on LaunchServices), and cmux first yields activation to the handler so
    /// cooperative activation lets it come forward. Returns false when no app opens `url`.
    @MainActor @discardableResult
    public func openInForeground(_ url: URL) -> Bool {
        if ExternalOpens.refusedHere {
            ExternalOpens.sayRefused("open", url)
            return false
        }
        guard let app = urlForApplication(toOpen: url) else { return false }
        if let bundleID = Bundle(url: app)?.bundleIdentifier {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        open([url], withApplicationAt: app, configuration: configuration)
        return true
    }

    /// Selects `urls` in a Finder window.
    public func revealInBackground(_ urls: [URL]) {
        if ExternalOpens.refusedHere {
            for url in urls { ExternalOpens.sayRefused("reveal", url) }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }
}

/// Whether this process may hand a URL or a file to another app through the sanctioned opens above.
///
/// A test process may not. A test that pressed a button whose open it did not replace (StarPromptOnceTests and
/// the star card's Open GitHub, 2026-12-02) opened the page in the default browser, and on a Mac nobody watches,
/// a CI Mac whose screen is captured, the window stayed until someone closed it. A test passes its own opener
/// (a recorder) where it checks what opens; a test that forgets gets "not opened" and a line on stderr naming
/// the URL. The app itself is unchanged.
public nonisolated struct ExternalOpens {
    public nonisolated init() {}
    /// This process's answer, read once.
    public static let refusedHere: Bool = {
        let process = ProcessInfo.processInfo
        return refuses(processName: process.processName, environment: process.environment)
    }()

    /// `swift test` runs Swift Testing in `swiftpm-testing-helper` and XCTest in `xctest`; an app test host has
    /// the XCTest variables (as `AcpmuxEnvironment.isTestProcess` and `UpdateLogFile.isTestProcess`).
    static func refuses(processName: String, environment: [String: String]) -> Bool {
        ["swiftpm-testing-helper", "xctest"].contains(processName)
            || ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"].contains { environment[$0] != nil }
    }

    /// Says on stderr (the test log) what was not opened, so the test that asked can be found.
    static func sayRefused(_ verb: String, _ url: URL) {
        let line = "cmux: a test process does not \(verb) \(url.absoluteString) in another app; pass the code under test an opener of its own\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}
#endif
