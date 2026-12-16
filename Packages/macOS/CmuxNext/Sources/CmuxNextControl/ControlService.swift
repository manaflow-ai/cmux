import AppKit
public import CmuxNextActions
import CmuxNextDaemon
public import CmuxNextSettings
public import Foundation
import os

/// Names an access-mode value that was set but not recognized, so a typo or a
/// retired mode never silently resolves to a broader one.
private let accessModeLog = Logger(subsystem: "com.cmuxterm.app.next", category: "control-socket")

/// The App's one-call entry point for the control socket.
///
/// ```swift
/// // applicationDidFinishLaunching, after actions are bound:
/// settings = SettingsController(registry: registry)
/// settings.start()
/// control = try? ControlService.start(registry: registry, settings: settings)
/// // applicationWillTerminate:
/// control?.stop()
/// ```
///
/// Path: ``LaunchIdentity/socketPath`` (the bundle/tag convention, or
/// `CMUX_NEXT_SOCKET_PATH`), with a symlink at its old `/tmp` name. Inherited `CMUX_*` variables never choose it.
/// Access mode: `CMUX_NEXT_SOCKET_MODE`, else cmux.json
/// `automation.socketControlMode`, else the mode classic cmux's Settings
/// window stored for this bundle (`classicMode`), else `automation` (any
/// process of this user; see ``defaultAccessMode``). The retired password mode fails closed
/// to `off`; plaintext socket passwords are never read from settings or env.
@MainActor
public final class ControlService {
    public let server: ControlSocketServer
    public let router: ControlRouter
    public let bridge: RegistryControlBridge
    private var listenerAccessMode: (@MainActor () -> ControlAccessMode)?

    init(server: ControlSocketServer, router: ControlRouter, bridge: RegistryControlBridge) {
        self.server = server
        self.router = router
        self.bridge = bridge
    }

    public var socketPath: String { server.configuration.path }

    /// A live control socket can outlive the app bundle that created it. This is
    /// the common update failure mode: the new app has a healthy daemon and a
    /// readable launch snapshot, while CLI mutations still reach the old app,
    /// whose sync barrier is no longer wired to the current daemon. Same-build
    /// duplicate launches are handled by ``SingleInstanceGuard`` and are never
    /// terminated here.
    public nonisolated static func shouldRecoverOwner(peerBundlePath: String?, peerBuild: String?,
                                                      currentBundlePath: String, currentBuild: String) -> Bool {
        if let peerBundlePath, peerBundlePath == currentBundlePath, peerBuild == currentBuild { return false }
        return peerBundlePath != nil || peerBuild != nil
    }

    /// Gracefully asks an older app that owns `path` to quit. The daemon and
    /// terminal hosts are separate processes, so this leaves running agents in
    /// place. The caller retries binding after the owner releases its socket.
    public nonisolated static func recoverStaleOwner(at path: String, currentBundlePath: String,
                                                     currentBuild: String, timeout: Duration = .seconds(3)) async -> Bool {
        let result: JSONValue
        do {
            result = try await ControlPeerClient.request(path: path, method: "system.identify", timeout: .seconds(1))
        } catch { return false }
        guard let object = result.objectValue else { return false }
        let peerPath = object["app_bundle_path"]?.stringValue
        let peerBuild = object["build"]?.stringValue
        guard shouldRecoverOwner(peerBundlePath: peerPath, peerBuild: peerBuild,
                                 currentBundlePath: currentBundlePath, currentBuild: currentBuild),
              let pid = object["pid"]?.intValue, pid > 1, pid != Int(getpid()),
              let app = NSRunningApplication(processIdentifier: pid_t(pid)), app.isTerminated == false else { return false }
        guard app.terminate() else { return false }
        // Give the app's normal termination path one bounded turn to close
        // its listener. This is a single wake, rather than polling a process
        // or socket in a loop.
        try? await Task.sleep(for: min(timeout, .milliseconds(250)))
        return !ControlSocketServer.socketIsLive(at: path)
    }

    /// Binds after the first window frame, so the launch probe can observe that frame without waiting for
    /// ``LaunchSettle``'s post-frame warm-up work.
    public static func startAfterFirstFrame(
        firstFrame: @escaping @MainActor () async -> Void,
        registry: ActionRegistry,
        settings: SettingsController?,
        launch: LaunchIdentity,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main,
        accessMode explicitMode: ControlAccessMode? = nil,
        frameSource: any ControlFrameSource = MainQueueFrameSource(),
        watchdog: MainThreadWatchdog? = nil,
        sessionConsent: SessionConsentResponder? = nil
    ) async throws -> ControlService {
        await firstFrame()
        return try start(registry: registry, settings: settings, launch: launch, environment: environment, bundle: bundle,
                         accessMode: explicitMode, frameSource: frameSource, watchdog: watchdog, sessionConsent: sessionConsent)
    }

    /// Resolves path and access mode, binds, and starts serving.
    public static func start(
        registry: ActionRegistry,
        settings: SettingsController?,
        launch: LaunchIdentity,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundle: Bundle = .main,
        accessMode explicitMode: ControlAccessMode? = nil,
        frameSource: any ControlFrameSource = MainQueueFrameSource(),
        watchdog: MainThreadWatchdog? = nil,
        sessionConsent: SessionConsentResponder? = nil,
        classicMode: String? = ControlService.classicStoredMode(.standard)
    ) throws -> ControlService {
        let listenerAccessMode: @MainActor () -> ControlAccessMode = {
            let configuredMode = settings?.snapshot.root.value(at: ["automation", "socketControlMode"])?.stringValue
            return Self.resolveAccessMode(explicit: explicitMode, environment: environment, configured: configuredMode,
                                          classic: classicMode)
        }
        let identity = ControlIdentity(
            version: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0",
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0",
            bundleID: launch.bundleID,
            tag: launch.tag,
            processID: getpid(),
            appBundlePath: bundle.bundleURL.path,
            appCLIPath: bundle.resourceURL.map { $0.appendingPathComponent("bin/cmux").path }
                .flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        )
        let service = try start(
            registry: registry,
            settingsStore: settings?.file,
            settingsWriter: settings,
            configuration: ControlSocketServer.Configuration(path: launch.socketPath, accessMode: listenerAccessMode(),
                                                             protectStateDirectory: protectsStateDirectory(launch),
                                                             trustedExecutables: bundledExecutables(bundle, environment: environment),
                                                             compatibilityLink: launch.compatibilityLink),
            identity: identity,
            frameSource: frameSource,
            watchdog: watchdog,
            sessionConsent: sessionConsent
        )
        service.listenerAccessMode = listenerAccessMode
        return service
    }

    /// Starts with an explicit configuration (tests, demos).
    public static func start(
        registry: ActionRegistry,
        settingsStore: (any ControlSettingsStore)?,
        settingsWriter: (any ControlSettingsWriter)? = nil,
        configuration: ControlSocketServer.Configuration,
        identity: ControlIdentity,
        frameSource: any ControlFrameSource = MainQueueFrameSource(),
        watchdog: MainThreadWatchdog? = nil,
        sessionConsent: SessionConsentResponder? = nil
    ) throws -> ControlService {
        let bridge = RegistryControlBridge(registry: registry)
        let router = ControlRouter(identity: identity, executor: bridge, settings: settingsStore, settingsWriter: settingsWriter,
                                   frameSource: frameSource)
        router.attach(watchdog: watchdog)
        bridge.attach(to: router)
        let server = ControlSocketServer(configuration: configuration, router: router)
        server.setSessionConsent(sessionConsent)
        try server.start()
        return ControlService(server: server, router: router, bridge: bridge)
    }

    public func stop() {
        server.stop()
        bridge.detach()
    }

    /// Closes open connections and applies the loaded access mode to the listener.
    /// The router and its methods stay registered.
    public func restartListener() throws {
        if let listenerAccessMode {
            try server.restart(accessMode: listenerAccessMode())
        } else {
            try server.restart()
        }
    }

    /// The mode when nothing chooses one. The socket file is 0600 in a
    /// directory only this user can read, so the kernel already limits it to
    /// this user; descent from the app adds no boundary and refuses this
    /// app's own terminals (their daemon is launchd's child) and agents run
    /// by other supervisors (acpmux). `cmuxOnly`, `password` and `off` stay
    /// available in cmux.json.
    public nonisolated static let defaultAccessMode: ControlAccessMode = .automation

    /// `explicit`, else `CMUX_NEXT_SOCKET_MODE`, else cmux.json, else classic's
    /// stored choice, else the default.
    ///
    /// `classic` is what classic cmux's Settings window saved in this bundle's
    /// preferences (``classicStoredMode(_:)``). After the in-place update from
    /// classic it keeps a person's `off` or `cmuxOnly` from opening up to the
    /// newer `automation` default; a value in cmux.json still wins.
    public nonisolated static func resolveAccessMode(
        explicit: ControlAccessMode?,
        environment: [String: String],
        configured: String?,
        classic: String? = nil
    ) -> ControlAccessMode {
        if let explicit { return explicit }
        var ignored: [(raw: String, source: String)] = []
        func recognized(_ raw: String?, source: String) -> ControlAccessMode? {
            guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            if let mode = parseAccessMode(raw) { return mode }
            ignored.append((raw, source))
            return nil
        }
        let mode = recognized(environment["CMUX_NEXT_SOCKET_MODE"], source: "CMUX_NEXT_SOCKET_MODE")
            ?? recognized(configured, source: "cmux.json automation.socketControlMode")
            ?? recognized(classic, source: "classic cmux socketControlMode")
            ?? defaultAccessMode
        for entry in ignored {
            accessModeLog.error(
                "ignoring unrecognized \(entry.source, privacy: .public) value \(entry.raw, privacy: .public); using \(mode.rawValue, privacy: .public)"
            )
        }
        return mode
    }

    /// The socket mode classic cmux stored in `defaults` (same bundle id, same
    /// domain): `socketControlMode`, or `off` for its older
    /// `socketControlEnabled = false` switch. Nil when classic stored none.
    public nonisolated static func classicStoredMode(_ defaults: UserDefaults) -> String? {
        if let raw = defaults.string(forKey: "socketControlMode") { return raw }
        if let enabled = defaults.object(forKey: "socketControlEnabled") as? Bool, !enabled { return "off" }
        return nil
    }

    /// Maps cmux.json / environment mode strings, including the old app's
    /// legacy aliases. `disabled` is `off`, `restricted` is cmux-only, and
    /// `password` stays `off`; an unrecognized value returns nil so
    /// ``resolveAccessMode`` can report it instead of widening silently.
    public nonisolated static func parseAccessMode(_ raw: String) -> ControlAccessMode? {
        switch raw.lowercased().filter({ $0.isLetter }) {
        case "off", "disabled": .off
        case "cmuxonly", "restricted": .cmuxOnly
        case "automation", "notifications": .automation
        case "password": .off
        case "allowall", "openaccess", "fullopenaccess", "full": .automation
        default: nil
        }
    }

    public nonisolated static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Whether `launch` names the canonical directory cmux owns, rather than an override parent.
    static func protectsStateDirectory(_ launch: LaunchIdentity) -> Bool {
        if launch.compatibilityLink != nil { return true }
        let parent = URL(fileURLWithPath: launch.socketPath).deletingLastPathComponent().standardizedFileURL.path
        return parent == ControlSocketPath.shared.stateDirectory()
    }

    /// The bundled cmux binary (`bin/cmux`, also run as `bin/cmux-tui`),
    /// whose processes host every terminal: `.cmuxOnly` admits their
    /// descendants. Includes the daemon binary the launcher resolves the
    /// same way (`CMUX_NEXT_TUI_BIN` in dev builds).
    static func bundledExecutables(_ bundle: Bundle, environment: [String: String]) -> Set<String> {
        var urls: [URL] = []
        if let bin = bundle.resourceURL?.appendingPathComponent("bin") {
            urls += ["cmux", "cmux-tui"].map { bin.appendingPathComponent($0) }
        }
        if let daemon = try? DaemonLauncher.resolveBinary(bundle: bundle, environment: environment) { urls.append(daemon) }
        return Set(urls.flatMap { [$0.path, $0.resolvingSymlinksInPath().path] })
    }
}
