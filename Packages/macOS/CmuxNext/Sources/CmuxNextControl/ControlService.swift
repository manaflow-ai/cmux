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
/// process of this user; see ``defaultAccessMode``). A value that is set but not
/// recognized, with no recognized one after it, fails closed to `cmuxOnly`
/// (``unrecognizedAccessMode``) and the app shows a warning. The retired password mode fails closed
/// to `off`; plaintext socket passwords are never read from settings or env.
@MainActor
public final class ControlService {
    public let server: ControlSocketServer
    public let router: ControlRouter
    public let bridge: RegistryControlBridge
    /// The one-line warning for a socket-mode value that was set but not recognized
    /// (``AccessModeResolution/warning``); the app shows it once after launch. Nil when none was ignored.
    public internal(set) var accessModeWarning: String?
    private var listenerAccessMode: (@MainActor () -> ControlAccessMode)?

    init(server: ControlSocketServer, router: ControlRouter, bridge: RegistryControlBridge) {
        self.server = server
        self.router = router
        self.bridge = bridge
    }

    public var socketPath: String { server.configuration.path }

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
        // The launch-time read also names an ignored value once, for the app's warning.
        let configuredAtLaunch = settings?.snapshot.root.value(at: ["automation", "socketControlMode"])?.stringValue
        let resolution = resolveAccessModeReport(explicit: explicitMode, environment: environment, configured: configuredAtLaunch,
                                                 classic: classicMode)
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
        service.accessModeWarning = resolution.warning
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

    /// The mode an unrecognized value resolves to when no other source names a
    /// recognized one: `cmuxOnly`, so a typo or a retired spelling never opens
    /// the socket to every process of this user. It is narrower than
    /// ``defaultAccessMode``, which still applies when nothing is set.
    public nonisolated static let unrecognizedAccessMode: ControlAccessMode = .cmuxOnly

    /// What ``resolveAccessModeReport(explicit:environment:configured:classic:)`` found: the mode in
    /// effect and, when a value was set but not recognized, the one-line warning the app shows.
    public nonisolated struct AccessModeResolution: Equatable, Sendable {
        public let mode: ControlAccessMode
        /// The first ignored value and the mode in effect, in one line; nil when every set value was recognized.
        public let warning: String?
    }

    /// `explicit`, else `CMUX_NEXT_SOCKET_MODE`, else cmux.json, else classic's
    /// stored choice, else the default.
    ///
    /// `classic` is what classic cmux's Settings window saved in this bundle's
    /// preferences (``classicStoredMode(_:)``). After the in-place update from
    /// classic it keeps a person's `off` or `cmuxOnly` from opening up to the
    /// newer `automation` default; a value in cmux.json still wins.
    ///
    /// A set value that is not recognized is skipped, so a later source can still decide; when none
    /// does, the mode is ``unrecognizedAccessMode`` (fail closed), not ``defaultAccessMode``.
    public nonisolated static func resolveAccessMode(
        explicit: ControlAccessMode?,
        environment: [String: String],
        configured: String?,
        classic: String? = nil
    ) -> ControlAccessMode {
        resolveAccessModeReport(explicit: explicit, environment: environment, configured: configured, classic: classic).mode
    }

    /// ``resolveAccessMode(explicit:environment:configured:classic:)``, with the warning for an
    /// ignored value. Every ignored value is also logged.
    public nonisolated static func resolveAccessModeReport(
        explicit: ControlAccessMode?,
        environment: [String: String],
        configured: String?,
        classic: String? = nil
    ) -> AccessModeResolution {
        if let explicit { return AccessModeResolution(mode: explicit, warning: nil) }
        var ignored: [(raw: String, source: String)] = []
        func recognized(_ raw: String?, source: String) -> ControlAccessMode? {
            guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            if let mode = parseAccessMode(raw) { return mode }
            ignored.append((raw, source))
            return nil
        }
        let named = recognized(environment["CMUX_NEXT_SOCKET_MODE"], source: "CMUX_NEXT_SOCKET_MODE")
            ?? recognized(configured, source: "cmux.json automation.socketControlMode")
            ?? recognized(classic, source: "classic cmux socketControlMode")
        let mode = named ?? (ignored.isEmpty ? defaultAccessMode : unrecognizedAccessMode)
        for entry in ignored {
            accessModeLog.error(
                "ignoring unrecognized \(entry.source, privacy: .public) value \(entry.raw, privacy: .public); using \(mode.rawValue, privacy: .public)"
            )
        }
        let warning = ignored.first.map {
            ControlStrings.format("control.accessMode.ignored", "Ignored socket mode “%1$@” in %2$@; the control socket uses %3$@.",
                                  $0.raw, $0.source, mode.rawValue)
        }
        return AccessModeResolution(mode: mode, warning: warning)
    }

    /// The toast detail under ``AccessModeResolution/warning``: how to set a recognized mode.
    public nonisolated static var accessModeWarningDetail: String {
        ControlStrings.text("control.accessMode.ignoredDetail",
                            "Set automation.socketControlMode in cmux.json to off, cmuxOnly or automation.")
    }

    /// The warning toast's button title.
    public nonisolated static var accessModeWarningAction: String {
        ControlStrings.text("control.accessMode.openSettings", "Open Settings")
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
    /// ``resolveAccessMode`` can report it and fail closed instead of widening silently.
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
