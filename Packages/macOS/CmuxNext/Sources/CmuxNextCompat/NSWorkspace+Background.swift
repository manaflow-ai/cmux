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
/// In a test process none of them reaches another app (``ExternalOpens``). That includes the opens that name their
/// app and the app launches below, which LaunchServices answers asynchronously: check-concurrency.sh keeps every
/// `open(_:withApplicationAt:configuration:)`, `open(_:configuration:)` and `openApplication(at:configuration:)` here.
extension NSWorkspace {
    /// Opens `url` in its default app; `completion` runs on the main actor with whether it opened.
    public func openInBackground(_ url: URL, completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        if ExternalOpens.refusedHere {
            ExternalOpens.sayRefused("open \(url.absoluteString) in another app")
            ExternalOpens.answer(completion, false)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            // The only sanctioned synchronous open (check-concurrency: workspace opens).
            let opened = NSWorkspace.shared.open(url)
            ExternalOpens.answer(completion, opened)
        }
    }

    /// Opens `urls` with the app at `app` (Open With, an editor, a browser the person picked). LaunchServices answers
    /// asynchronously, so nothing waits; `completion` runs on the main actor with whether the app opened them.
    /// Returns false, without asking LaunchServices, in a test process (``ExternalOpens``); true once the open is
    /// asked for.
    @discardableResult
    public func openInBackground(_ urls: [URL], withApplicationAt app: URL,
                                 configuration: OpenConfiguration = OpenConfiguration(),
                                 completion: (@MainActor @Sendable (Bool) -> Void)? = nil) -> Bool {
        if ExternalOpens.refusedHere {
            for url in urls { ExternalOpens.sayRefused("open \(url.absoluteString) with \(app.path)") }
            ExternalOpens.answer(completion, false)
            return false
        }
        // The sanctioned open with a named app (check-concurrency: workspace app opens).
        open(urls, withApplicationAt: app, configuration: configuration) { _, error in
            ExternalOpens.answer(completion, error == nil)
        }
        return true
    }

    /// ``openInBackground(_:withApplicationAt:configuration:completion:)``, awaited: true when the app opened `urls`;
    /// false when it did not, or in a test process.
    public func openAwaitingResult(_ urls: [URL], withApplicationAt app: URL,
                                   configuration: OpenConfiguration = OpenConfiguration()) async -> Bool {
        await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            openInBackground(urls, withApplicationAt: app, configuration: configuration) { done.resume(returning: $0) }
        }
    }

    /// Launches the app at `app`, or brings it forward when it runs, with `configuration`'s arguments and options.
    /// LaunchServices answers asynchronously; `completion` runs on the main actor with whether it launched. Returns
    /// false, without asking LaunchServices, in a test process (``ExternalOpens``); true once the launch is asked for.
    @discardableResult
    public func openApplicationInBackground(at app: URL, configuration: OpenConfiguration = OpenConfiguration(),
                                            completion: (@MainActor @Sendable (Bool) -> Void)? = nil) -> Bool {
        if ExternalOpens.refusedHere {
            ExternalOpens.sayRefused("launch \(app.path)")
            ExternalOpens.answer(completion, false)
            return false
        }
        // The sanctioned app launch (check-concurrency: workspace app opens).
        openApplication(at: app, configuration: configuration) { _, error in
            ExternalOpens.answer(completion, error == nil)
        }
        return true
    }

    /// ``openApplicationInBackground(at:configuration:completion:)`` for a caller that watches the launched process (an
    /// update hand-off's new copy): `completion` runs on the main actor with its pid, or nil and why it did not launch.
    /// Returns false, without asking LaunchServices, in a test process (``ExternalOpens``); true once the launch is asked for.
    @discardableResult
    public func launchApplicationInBackground(at app: URL, configuration: OpenConfiguration = OpenConfiguration(),
                                              completion: @escaping @MainActor @Sendable (pid_t?, String?) -> Void) -> Bool {
        if ExternalOpens.refusedHere {
            ExternalOpens.sayRefused("launch \(app.path)")
            // task-owner: one main-actor hop to report the refused launch; nothing to cancel
            Task { @MainActor in completion(nil, "refused in a test process") }
            return false
        }
        // The sanctioned app launch (check-concurrency: workspace app opens).
        openApplication(at: app, configuration: configuration) { launched, error in
            let pid = launched?.processIdentifier
            let message = error.map { String(describing: $0) } ?? (pid == nil ? "no process" : nil)
            // task-owner: one main-actor hop to report the launch; nothing to cancel
            Task { @MainActor in completion(pid, message) }
        }
        return true
    }

    /// Opens `url` in its default app and brings that app to the front: for an open the person
    /// asked for (Sign In), where a page that appears behind cmux reads as a click that did
    /// nothing. Call it from the click, while cmux is active. The open is asynchronous (it never
    /// waits on LaunchServices), and cmux first yields activation to the handler so
    /// cooperative activation lets it come forward. Returns false when no app opens `url`.
    @MainActor @discardableResult
    public func openInForeground(_ url: URL) -> Bool {
        if ExternalOpens.refusedHere {
            ExternalOpens.sayRefused("open \(url.absoluteString) in another app")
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
            for url in urls { ExternalOpens.sayRefused("reveal \(url.absoluteString) in another app") }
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
    /// This process's answer, read once: the shared test-process rule (``TestProcess``).
    public static let refusedHere: Bool = TestProcess.isCurrent

    /// Says on stderr (the test log) what was not opened, so the test that asked can be found.
    static func sayRefused(_ what: String) {
        let line = "cmux: a test process does not \(what); pass the code under test an opener of its own\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    /// Reports an open's outcome to `completion` on the main actor.
    static func answer(_ completion: (@MainActor @Sendable (Bool) -> Void)?, _ opened: Bool) {
        guard let completion else { return }
        // task-owner: one main-actor hop to report the open; nothing to cancel
        Task { @MainActor in completion(opened) }
    }
}
#endif
