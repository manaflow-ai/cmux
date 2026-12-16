#if os(iOS)
import Foundation
import Observation
import OSLog
import UIKit
import WebKit

private let log = Logger(subsystem: "dev.cmux.mobile", category: "ondevice-linux")

/// A small Linux running on this iPhone: v86 (an x86 PC in WebAssembly) boots a Buildroot kernel with a
/// busybox userland inside a hidden `WKWebView`, so the code runs in WebKit's sandboxed web content process
/// like any page's WebAssembly. Two serial lines come out of it:
/// - the console (`ttyS0`): the person's shell, shown in the terminal tab (``LinuxTerminalSession``);
/// - a hidden shell (`ttyS1`) the agent runs its commands in (``run(_:timeout:)``), so a tool call never
///   types into the person's terminal. Both see the same files.
///
/// One machine per app (``shared``), started on first use and kept while the app runs; the terminal tab and
/// the agent chat come and go around it. The guest lives in `Resources/linux` (see its NOTICE.md), which only
/// DEV builds carry.
@MainActor
@Observable
public final class LinuxMachine {
    public static let shared = LinuxMachine()

    public enum Phase: Equatable, Sendable {
        /// Not started yet.
        case idle
        /// The page and the emulator's files are loading.
        case loading
        /// The kernel is booting (its log is on the console).
        case booting
        /// The shell is up: typing and agent commands work.
        case ready
        /// It could not start, or stopped: why, in words for the person.
        case failed(String)

        public var isRunning: Bool { self == .loading || self == .booting || self == .ready }
    }

    /// One agent command's result.
    public struct RunResult: Equatable, Sendable {
        public var output: String
        public var status: Int
        public var timedOut: Bool
        public var milliseconds: Int
    }

    public private(set) var phase: Phase = .idle
    /// From `start()` to the shell's prompt, once it booted.
    public private(set) var bootMilliseconds: Int?
    /// The guest's size on disk, for the boot line ("12.5 MB").
    public let guestBytes: Int

    /// Everything the console printed since this boot (capped), replayed to a terminal that opens later.
    @ObservationIgnored private var transcript = Data()
    @ObservationIgnored private var listeners: [UUID: @MainActor (Data) -> Void] = [:]
    @ObservationIgnored private var phaseListeners: [UUID: @MainActor (Phase) -> Void] = [:]
    @ObservationIgnored private var webView: WKWebView?
    @ObservationIgnored private var pageReady = false
    @ObservationIgnored private var pendingCalls: [String] = []
    @ObservationIgnored private var runs: [String: CheckedContinuation<RunResult, Never>] = [:]
    @ObservationIgnored private var nextRun = 0
    @ObservationIgnored private var startedAt = Date()
    @ObservationIgnored private var lastSize: (columns: Int, rows: Int)?

    static let transcriptLimit = 2 * 1024 * 1024
    static let scheme = "cmux-linux"

    /// The bundled guest, or nil when this build left it out (every build but Debug and Demo).
    nonisolated static var guestFolder: URL? {
        guard let folder = Bundle.module.url(forResource: "linux", withExtension: nil),
              FileManager.default.fileExists(atPath: folder.appendingPathComponent("linux.bin").path) else { return nil }
        return folder
    }

    init() {
        guestBytes = Self.guestFolder.map { folder in
            ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
                .compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
                .reduce(0, +)
        } ?? 0
    }

    // MARK: Lifecycle

    /// Boots the machine if it is not running. Safe to call from every view that needs it.
    public func start() {
        guard !phase.isRunning else { return }
        // A failed machine stays failed (its reason on screen) until `restart()`: the terminal and the agent
        // both ask for it, and a second boot would print the reason twice.
        if case .failed = phase { return }
        guard let folder = Self.guestFolder else {
            setPhase(.failed(String(localized: "This build doesn't include Linux. It comes with Debug and Demo builds only.")))
            return
        }
        startedAt = Date()
        bootMilliseconds = nil
        transcript = Data()
        pageReady = false
        pendingCalls = []
        setPhase(.loading)
        let size = ByteCountFormatter.string(fromByteCount: Int64(guestBytes), countStyle: .file)
        emitConsole(Data("\u{1B}[2mStarting Linux on this iPhone (\(size), runs offline)…\u{1B}[0m\r\n".utf8))
        #if DEBUG
        // A UI test's failed boot: `-cmux-mobile-ondevice-linux-fail CODE` (a linux-host.js error code).
        if let code = UserDefaults.standard.string(forKey: "cmux-mobile-ondevice-linux-fail") {
            fail(Self.message(code: code, detail: nil))
            return
        }
        #endif

        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(GuestFiles(folder: folder), forURLScheme: Self.scheme)
        configuration.userContentController.add(MessageProxy(self), name: "linux")
        // Nothing of the page persists: the guest is rebuilt from the bundle on every boot.
        configuration.websiteDataStore = .nonPersistent()
        configuration.suppressesIncrementalRendering = true
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: configuration)
        view.navigationDelegate = NavigationProxy.shared
        NavigationProxy.shared.machine = self
        view.isUserInteractionEnabled = false
        view.alpha = 0.01
        view.accessibilityElementsHidden = true
        webView = view
        attach(view)
        view.load(URLRequest(url: URL(string: "\(Self.scheme)://guest/index.html")!))
        log.info("ondevice-linux: start (guest \(self.guestBytes, privacy: .public) bytes)")
    }

    /// Stops the machine and boots a fresh one (its files are gone: the guest runs from memory).
    public func restart() {
        stop()
        start()
    }

    /// Stops the machine. Running agent commands end with status 137.
    public func stop() {
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "linux")
        webView?.removeFromSuperview()
        webView = nil
        pageReady = false
        pendingCalls = []
        for (_, waiter) in runs { waiter.resume(returning: RunResult(output: "", status: 137, timedOut: false, milliseconds: 0)) }
        runs = [:]
        setPhase(.idle)
    }

    /// A web view runs its timers only while it is in a window: the machine's lives, nearly invisible and
    /// untouchable, in the app's key window, under whatever is on screen.
    private func attach(_ view: WKWebView) {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else {
            log.error("ondevice-linux: no window to run in")
            return
        }
        window.insertSubview(view, at: 0)
    }

    // MARK: The console (the person's terminal)

    /// Listens to the console: `replay` gets everything printed since this boot first.
    public func addConsoleListener(_ id: UUID, replay: Bool = true, _ listener: @escaping @MainActor (Data) -> Void) {
        if replay, !transcript.isEmpty { listener(transcript) }
        listeners[id] = listener
    }

    public func removeConsoleListener(_ id: UUID) { listeners[id] = nil }

    public func addPhaseListener(_ id: UUID, _ listener: @escaping @MainActor (Phase) -> Void) {
        phaseListeners[id] = listener
        listener(phase)
    }

    public func removePhaseListener(_ id: UUID) { phaseListeners[id] = nil }

    /// Keys typed in the terminal. Dropped until the shell is up (the boot log takes no input).
    public func sendConsole(_ bytes: Data) {
        guard phase == .ready, !bytes.isEmpty else { return }
        call("cmuxLinux.tty(\(Self.jsString(bytes.base64EncodedString())))")
    }

    /// The terminal's grid: the guest's console has no size of its own (a serial line).
    public func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0 else { return }
        if let lastSize, lastSize == (columns, rows) { return }
        lastSize = (columns, rows)
        call("cmuxLinux.resize(\(columns), \(rows))")
    }

    // MARK: The agent's shell

    /// Runs `command` in the agent's shell (`sh`, in its last folder, `/root` at first) and returns what it
    /// printed (stdout and stderr) and its exit status. A command still running after `timeout` is stopped
    /// (^C) and returns what it printed so far, `timedOut`. Waits for the boot first.
    public func run(_ command: String, timeout: Duration = .seconds(30)) async -> RunResult {
        start()
        if case .failed(let why) = phase { return RunResult(output: why, status: -1, timedOut: false, milliseconds: 0) }
        nextRun += 1
        let id = "r\(nextRun)"
        let ms = Int(timeout.components.seconds * 1000)
        return await withCheckedContinuation { continuation in
            runs[id] = continuation
            call("cmuxLinux.exec(\(Self.jsString(id)), \(Self.jsString(command)), \(ms))")
        }
    }

    /// Stops the agent's running command (Stop in the chat).
    public func interruptAgent() { call("cmuxLinux.interrupt()") }

    // MARK: Bridge

    private func call(_ script: String) {
        guard let webView else { return }
        guard pageReady else {
            pendingCalls.append(script)
            return
        }
        webView.evaluateJavaScript(script) { _, error in
            if let error { log.error("ondevice-linux: call failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    fileprivate func received(_ body: Any) {
        guard let event = body as? [String: Any], let type = event["type"] as? String else { return }
        switch type {
        case "page":
            pageReady = true
            webView?.evaluateJavaScript("cmuxLinux.start({motd: \(Self.jsString(Self.motd)), memoryMB: 128})")
            let calls = pendingCalls
            pendingCalls = []
            for script in calls { call(script) }
        case "tty":
            if let b64 = event["data"] as? String, let data = Data(base64Encoded: b64) { emitConsole(data) }
        case "phase":
            switch event["phase"] as? String {
            case "loading": setPhase(.loading)
            case "booting": setPhase(.booting)
            case "ready":
                setPhase(.ready)
                if let lastSize { call("cmuxLinux.resize(\(lastSize.columns), \(lastSize.rows))") }
            case "error":
                let detail = event["detail"] as? [String: Any]
                fail(Self.message(code: detail?["code"] as? String, detail: detail?["message"] as? String))
            default: break
            }
        case "metrics":
            bootMilliseconds = (event["bootMs"] as? NSNumber)?.intValue
            log.info("ondevice-linux: shell up in \(self.bootMilliseconds ?? -1, privacy: .public) ms")
        case "exec":
            guard let id = event["id"] as? String else { return }
            guard let waiter = runs.removeValue(forKey: id) else { return }
            waiter.resume(returning: RunResult(
                output: (event["output"] as? String) ?? "",
                status: (event["status"] as? NSNumber)?.intValue ?? -1,
                timedOut: (event["timedOut"] as? Bool) ?? false,
                milliseconds: (event["ms"] as? NSNumber)?.intValue ?? 0
            ))
        default:
            break
        }
    }

    fileprivate func fail(_ message: String) {
        log.error("ondevice-linux: failed: \(message, privacy: .public)")
        emitConsole(Data("\r\n\u{1B}[31m\(message)\u{1B}[0m\r\n".utf8))
        for (_, waiter) in runs { waiter.resume(returning: RunResult(output: message, status: -1, timedOut: false, milliseconds: 0)) }
        runs = [:]
        webView?.removeFromSuperview()
        webView = nil
        setPhase(.failed(message))
    }

    private func setPhase(_ next: Phase) {
        guard phase != next else { return }
        phase = next
        for listener in phaseListeners.values { listener(next) }
    }

    private func emitConsole(_ data: Data) {
        transcript.append(data)
        if transcript.count > Self.transcriptLimit { transcript.removeFirst(transcript.count - Self.transcriptLimit / 2) }
        for listener in listeners.values { listener(data) }
    }

    /// The welcome, in lines that fit a phone's terminal (about 40 columns) without wrapping.
    static let motd = """
    \u{1B}[1mLinux on this iPhone\u{1B}[0m (Buildroot, busybox)
    Runs offline, in WebKit. Try ls, vi, lua.
    Your agent works in these same files.

    """

    /// Words for the person for a page error (`linux-host.js` codes).
    static func message(code: String?, detail: String?) -> String {
        switch code {
        case "webassembly_unavailable":
            String(localized: "WebAssembly is off on this iPhone (Lockdown Mode turns it off), so Linux can't run here.")
        case "boot_timeout":
            String(localized: "Linux took too long to start. Restart to try again.")
        case "asset_missing":
            String(localized: "Linux's files are missing from this build.")
        case "web_process_ended":
            String(localized: "iOS stopped Linux to free memory. Restart to boot it again.")
        default:
            detail.map { String(localized: "Linux stopped: \($0)") } ?? String(localized: "Linux stopped.")
        }
    }

    /// `value` as a JavaScript string literal (JSON's escaping is JavaScript's).
    static func jsString(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }
}

/// The page's messages, without the user content controller holding the machine.
private final class MessageProxy: NSObject, WKScriptMessageHandler {
    weak var machine: LinuxMachine?

    @MainActor init(_ machine: LinuxMachine) { self.machine = machine }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { machine?.received(message.body) }
    }
}

/// The web content process can be ended by iOS under memory pressure: the machine says so.
@MainActor
private final class NavigationProxy: NSObject, WKNavigationDelegate {
    static let shared = NavigationProxy()
    weak var machine: LinuxMachine?

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        machine?.fail(LinuxMachine.message(code: "web_process_ended", detail: nil))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        machine?.fail(LinuxMachine.message(code: nil, detail: error.localizedDescription))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        machine?.fail(LinuxMachine.message(code: nil, detail: error.localizedDescription))
    }
}

/// Serves the bundled guest to the page as `cmux-linux://guest/<file>`: a custom scheme, so the page's
/// fetches of the WebAssembly and the kernel are same-origin requests with the right types, and nothing
/// else on disk is reachable (a name with a slash or a dot-dot is refused).
private final class GuestFiles: NSObject, WKURLSchemeHandler {
    let folder: URL

    init(folder: URL) { self.folder = folder }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        MainActor.assumeIsolated { serve(task) }
    }

    @MainActor private func serve(_ task: any WKURLSchemeTask) {
        let name = task.request.url?.lastPathComponent ?? ""
        let types = ["html": "text/html", "js": "text/javascript", "wasm": "application/wasm", "md": "text/plain"]
        guard !name.isEmpty, !name.contains(".."), task.request.url?.pathComponents.count == 2,
              let data = try? Data(contentsOf: folder.appendingPathComponent(name)), let url = task.request.url else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let type = types[(name as NSString).pathExtension] ?? "application/octet-stream"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": type, "Content-Length": "\(data.count)", "Cache-Control": "no-store",
        ])!
        task.didReceive(response)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
#endif
