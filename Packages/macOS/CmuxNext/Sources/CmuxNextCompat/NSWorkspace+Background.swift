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
extension NSWorkspace {
    /// A test process (`swift test`, `xctest`) never opens a URL or app for real: on a CI Mac nobody
    /// watches, an open with no app for it leaves a CoreServicesUIAgent alert up until someone presses
    /// OK, and one with an app starts that app (cmux17 and cmuxs-mac-mini-6, `vscode://auth?code=1`,
    /// 2026-11-30). Opens here are refused, said on stderr, and reported as not opened;
    /// a test injects its own opener and asserts on the URL instead.
    /// A harness-driven app (`CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS=1`, any build) refuses too: the
    /// mini-6 alert came from a cmux app a live auth-flows run drove (browser-auth-flows-live.py c10).
    /// Detector: scripts/lint-test-workspace-opens.py (no test target calls NSWorkspace's opens).
    public static let refusesOpensInTestProcess: Bool = {
        let process = ProcessInfo.processInfo
        return ["swiftpm-testing-helper", "xctest"].contains(process.processName)
            || process.environment["CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS"] == "1"
            || ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"].contains { process.environment[$0] != nil }
    }()

    private func refusedInTest(_ url: URL) -> Bool {
        guard Self.refusesOpensInTestProcess else { return false }
        FileHandle.standardError.write(Data("NSWorkspace: a test or harness-driven process does not open \(url.absoluteString) (inject an opener)\n".utf8))
        return true
    }

    /// Opens `url` in its default app; `completion` runs on the main actor with whether it opened.
    public func openInBackground(_ url: URL, completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        if refusedInTest(url) {
            // task-owner: one main-actor hop to report the refusal; nothing to cancel
            if let completion { Task { @MainActor in completion(false) } }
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
        if refusedInTest(url) { return false }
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
        DispatchQueue.global(qos: .userInitiated).async {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }
}
#endif
