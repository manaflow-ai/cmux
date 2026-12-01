import CmuxNextCompat
import CmuxNextDaemon
public import CmuxNextWakeups
public import Foundation

/// Thin process adapter: Rust resolves and validates the selected environment before app services start.
public struct CloudEnvironmentBootstrap: Sendable {
    let work: BackgroundWork

    public init(work: BackgroundWork) { self.work = work }

    /// The launch's read and the refresh that follows it once the window is up (``resolveAtLaunch()``).
    public typealias LaunchRead = (selection: CloudRuntimeSelection, refresh: @Sendable () async -> Void)

    /// ``resolveAtLaunch()`` started at once off the main thread, from `main`: the CLI's spawn and run overlap
    /// AppKit's start instead of running after applicationDidFinishLaunching, where the main thread waited for it.
    /// Cancelling the task (Quit before the answer) kills the CLI, as before.
    public static func startAtLaunch(work: BackgroundWork) -> Task<LaunchRead, any Error> {
        // task-owner: AppDelegate.cloudEnvironment; awaited by its cloudBootstrap, which cancels it at Quit.
        Task.detached(priority: .userInitiated) { try await CloudEnvironmentBootstrap(work: work).resolveAtLaunch() }
    }

    /// The launch's read, with no network read when it can (`resolve(cacheFirst:)`): the fetch held every launch's
    /// first window up to 1.5 s (cmuxterm-hq#7289). `refresh`, awaited once the window is up by the task that owns
    /// the launch read, fetches the backend's client-config into the cache for the next launch; it does nothing when
    /// this read already fetched it. Cancelling that task (Quit) kills the CLI (ProcessRunner), and the CLI's cache
    /// write is fenced by when its fetch started, so an older fetch never replaces a newer one's cache.
    /// Its launch marks (`cloud_env.*`) say where the wait before the app's launch work goes (goal next-launch-instant).
    /// The read runs in this process first (``readInProcess(mark:)``); the CLI answers only what that cannot.
    public func resolveAtLaunch() async throws -> (selection: CloudRuntimeSelection, refresh: @Sendable () async -> Void) {
        let mark: @Sendable (String) -> Void = { DaemonLaunchTimings.shared.mark($0) }
        let inProcess = Self.readInProcess(mark: mark)
        let selection = if let inProcess { inProcess } else { try await resolve(cacheFirst: true, mark: mark) }
        guard selection.configSource != "backend" else { return (selection, {}) }
        return (selection, { [self] in
            guard !Task.isCancelled else { return }
            _ = try? await resolve()
        })
    }

    /// The CLI's cache-first read without the CLI (CloudEnvironmentLaunchRead): a fresh copy's first CLI run
    /// held the launch 523 to 662 ms. nil sends the launch to the CLI: a fetch, a failure (the CLI's error is the
    /// one shown), no bundle identifier, or a selection for another bundle.
    static func readInProcess(mark: @Sendable (String) -> Void) -> CloudRuntimeSelection? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let environment = ProcessInfo.processInfo.environment
        mark("cloud_env.in_process_start")
        guard let json = CloudEnvironmentLaunchRead().selectionJSON(bundleID: bundleID, home: environment["HOME"] ?? NSHomeDirectory(),
                                                                  arguments: ProcessInfo.processInfo.arguments, environment: environment),
              let selection = try? CloudRuntimeSelection.decode(json), selection.bundleId == bundleID else { return nil }
        mark("cloud_env.in_process")
        return selection
    }

    /// cacheFirst: the launch's read. A validated cached client-config, else a known backend's built-in one, answers
    /// with no network read; only a custom origin with no cache is fetched.
    /// `mark` names each step's end (the launch read's marks, ``resolveAtLaunch()``).
    public func resolve(persisted: Bool = false, cacheFirst: Bool = false,
                        mark: @Sendable (String) -> Void = { _ in }) async throws -> CloudRuntimeSelection {
        mark("cloud_env.start")
        guard let cli = await BundledExecutable.cli(resources: Bundle.main.resourceURL, work: work).resolve() else {
            throw DaemonError.launchFailed("The bundled cmux CLI is unavailable.")
        }
        mark("cloud_env.cli_resolved")
        defer { mark("cloud_env.cli_exited") }
        var environment = ProcessInfo.processInfo.environment
        // A source CLI override still resolves the actual app's namespace.
        if let bundleID = Bundle.main.bundleIdentifier { environment["CMUX_BUNDLE_ID"] = bundleID }
        let launchArguments = try JSONSerialization.data(withJSONObject: ProcessInfo.processInfo.arguments)
        // timeout: a wedged bundled CLI must not prevent the app from finishing
        // launch; ProcessRunner kills and reaps it so the unavailable fallback runs.
        let result = try await ProcessRunner.run(executable: cli,
            arguments: ["--json", "cloud", "env", "get"] + (cacheFirst ? ["--cache-first"] : []) + (persisted ? ["--persisted"]
                : ["--launch-args", String(decoding: launchArguments, as: UTF8.self)]),
            environment: environment, timeout: .seconds(30), clock: ContinuousClock())
        guard result.status == 0 else {
            throw DaemonError.launchFailed("Could not resolve this app's Cloud environment: " + String(decoding: result.stderr, as: UTF8.self))
        }
        let selection = try CloudRuntimeSelection.decode(result.stdout)
        guard selection.bundleId == Bundle.main.bundleIdentifier else {
            throw DaemonError.launchFailed("The Cloud environment belongs to another app bundle.")
        }
        return selection
    }
    /// Forwards create-option validation to Rust's selected backend capability contract.
    public func checkCreate(backend: URL, params: Data) async throws {
        guard let cli = await BundledExecutable.cli(resources: Bundle.main.resourceURL, work: work).resolve() else {
            throw DaemonError.launchFailed("The bundled cmux CLI is unavailable.")
        }
        var environment = ProcessInfo.processInfo.environment
        if let bundleID = Bundle.main.bundleIdentifier { environment["CMUX_BUNDLE_ID"] = bundleID }
        // timeout: capability validation is a preflight for a user action; a
        // wedged CLI must be killed and reaped so the caller can show failure.
        let result = try await ProcessRunner.run(executable: cli,
            arguments: ["--json", "cloud", "env", "check-create", "--backend", backend.absoluteString,
                        "--params", String(decoding: params, as: UTF8.self)],
            environment: environment, timeout: .seconds(30), clock: ContinuousClock())
        guard result.status == 0 else {
            throw CreateRefused(stderr: result.stderr)
        }
    }

    /// `check-create` refused the create's options (a capability the backend does not advertise, such as
    /// `machine_create.bootstrap` for a repository): the CLI's own sentence, which the create's failure shows.
    public struct CreateRefused: LocalizedError, Equatable, Sendable {
        public let message: String
        public var errorDescription: String? { message }
        public init(stderr: Data) {
            let text = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            message = text.isEmpty ? "The Cloud backend refused this machine's options." : text
        }
    }

    public func startRelaunch() async throws -> Int32 {
        guard let cli = await BundledExecutable.cli(resources: Bundle.main.resourceURL, work: work).resolve() else {
            throw DaemonError.launchFailed("The bundled cmux CLI is unavailable.")
        }
        let appPID = ProcessInfo.processInfo.processIdentifier
        let bundlePath = Bundle.main.bundleURL.path
        return try await work.run(.userVisible, mayBlock: .system) {
            let process = Process()
            process.executableURL = cli
            process.arguments = ["cloud", "env", "relaunch", "--pid", String(appPID), "--bundle-path", bundlePath]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            OpenDescriptors.noteBudgetSoon(launching: process)
            try process.run()
            return process.processIdentifier
        }
    }
}
