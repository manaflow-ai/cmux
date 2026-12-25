import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCrashReporting
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextHomeEngine
import CmuxNextSettings
import Foundation

extension CrashReporter {
    /// This launch's crash reporter (cx-urd.58): the bundle's channel and
    /// version, the user's `sendAnonymousTelemetry` choice in the app's own
    /// defaults (shared with the main app's same-channel bundle), and a
    /// forced `DisableTelemetry` from the managed domains, all read once.
    static func forThisLaunch(
        bundleID: String?,
        info: [String: Any] = Bundle.main.infoDictionary ?? [:],
        defaults: UserDefaults = .standard,
        managed: any ManagedPreferenceReader = ManagedPreferenceLocation.reader(keys: [CrashReportingPolicy.disableTelemetryPolicyKey]),
        environment: [String: String] = ProcessInfo.processInfo.environment, processName: String = ProcessInfo.processInfo.processName,
        isDebugBuild: Bool = DevTools.isDebugBuild
    ) -> CrashReporter {
        let forced = managed.read().forced[CrashReportingPolicy.disableTelemetryPolicyKey]?.boolValue == true
        return CrashReporter(policy: CrashReportingPolicy(
            bundleID: bundleID,
            shortVersion: info["CFBundleShortVersionString"] as? String ?? "0",
            build: info["CFBundleVersion"] as? String ?? "0",
            isDebugBuild: isDebugBuild,
            telemetryOptIn: CrashReportingPolicy.telemetryOptIn(in: defaults), managedDisablesTelemetry: forced,
            processEnvironment: environment, processName: processName), identity: CrashReportIdentity(defaults: defaults, info: info))
    }
}

/// The app process's crash reporting (cx-urd.58): the Sentry reporter and
/// the helper crash report forwarder. Starts only for the app itself
/// (`marksRun`), after the run marker installed its signal handlers.
struct AppCrashReporting: Sendable {
    let reporter: CrashReporter
    /// Nil outside the app process. With reports off it only marks reports done. The second reads jetsam records.
    let forwarder: SystemCrashForwarder?, jetsam: SystemCrashForwarder?
    /// The app's cmux-tui owner's panic log (cx-urd.59); nil outside the app process.
    let ownerPanics: OwnerPanicForwarder?
    /// The app's acpmux daemon's panic log (`$ACPMUX_HOME/panics.jsonl`); nil outside the app
    /// process or with no acpmux.
    let acpmuxPanics: OwnerPanicForwarder?
    /// This build's Chief host's panic log (`<mux home>/optchat/panics.jsonl`); nil outside the app process.
    let chiefPanics: OwnerPanicForwarder?

    init(environment: AppEnvironment) {
        reporter = CrashReporter.forThisLaunch(bundleID: environment.launch.bundleID)
        guard environment.marksRun else {
            forwarder = nil; jetsam = nil
            ownerPanics = nil
            acpmuxPanics = nil
            chiefPanics = nil
            return
        }
        let sends = reporter.start()
        let forwarder = SystemCrashForwarder(
            stateFile: AppRunMarker.standardDirectory(bundleID: environment.launch.bundleID)
                .appending(path: "crash-forwarder.json"),
            bundlePath: Bundle.main.bundlePath, mainExecutable: Bundle.main.executablePath, sends: sends)
        forwarder.start()
        self.forwarder = forwarder
        let state = AppRunMarker.standardDirectory(bundleID: environment.launch.bundleID)
        jetsam = .jetsam(stateFile: state.appending(path: "jetsam-forwarder.json", directoryHint: .notDirectory),
                         bundle: Bundle.main.bundleURL, mainExecutable: Bundle.main.executableURL, sends: sends).started()
        ownerPanics = .started(log: OwnerPanicForwarder.log(stateRoot: Self.ownerStateRoot(stateDirectory: environment.daemonStateDirectory),
                                                            session: environment.daemonSession),
                               stateDirectory: state, stateName: "owner-panic-forwarder.json", sends: sends)
        // A panic in a daemon request task ends only that task: before this log, the
        // 2026-10-14 sort panic reached only daemon.log.
        acpmuxPanics = Self.acpmuxHome(environment: environment).map {
            .started(log: RustPanicSource.acpmuxLog(acpmuxHome: $0), stateDirectory: state,
                     stateName: "acpmux-panic-forwarder.json", sends: sends, source: .acpmux)
        }
        // The Chief host outlives the app; its panics wait in its log for the next launch.
        chiefPanics = .started(log: RustPanicSource.chiefLog(muxHome: HomeBrainHost.muxHome(tag: environment.tag)),
                               stateDirectory: state, stateName: "chief-panic-forwarder.json", sends: sends, source: .chief)
        Self.installLayoutPassGuard(reporter: reporter)
        UncaughtExceptionRecorder.reportLostExecutors { [reporter] message, name, frames in reporter.captureNonFatal(
            message, type: "SwiftExecutorLost", fingerprint: ["swift-executor-lost", name], extra: ["throw": frames]) }
    }

    /// A layout feedback loop (one view laid out more than
    /// its window's LayoutPassGuard limit in one window layout) is reported, with
    /// the view's class, before AppKit throws its layout-pass exception.
    static func installLayoutPassGuard(reporter: CrashReporter) {
        let guardian = LayoutPassGuard.shared
        guardian.onLoop = { report in
            reporter.captureNonFatal(
                "layout loop: \(report.viewClass) laid out \(report.passes) times in one window layout",
                type: "LayoutLoop", fingerprint: ["layout-loop", report.viewClass],
                tags: ["layout_loop_view": report.viewClass, "layout_loop_window": report.windowClass ?? "none",
                       "layout_loop_limit": String(report.limit)],
                extra: ["ancestry": report.ancestry.joined(separator: " < ")])
        }
        guardian.install()
    }

    /// The home of the acpmux daemon this app starts (the same rule as its agent panes).
    static func acpmuxHome(environment: AppEnvironment) -> URL? {
        let bin = Bundle.main.resourceURL?.appendingPathComponent("bin", isDirectory: true)
        return AcpmuxEnvironment.resolve(build: environment.build, bundledBinDirectory: bin,
                                         environment: ProcessInfo.processInfo.environment)?.home
    }

    /// The owner's state root: the parent of its sessions directory, which
    /// is the build's `CMUX_TUI_STATE_DIR` (DaemonLauncher.appNames) or cmux-tui's default.
    static func ownerStateRoot(stateDirectory: URL?) -> URL {
        let sessions = stateDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/cmux-tui/sessions", directoryHint: .isDirectory)
        return sessions.deletingLastPathComponent()
    }
}
