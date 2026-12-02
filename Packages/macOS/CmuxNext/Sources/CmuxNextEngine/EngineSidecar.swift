import CmuxNextCompat
import Darwin
public import Foundation
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine")

/// Where a ready engine listens. Only this app reaches it: it binds loopback and every request
/// needs a bearer token from ``EngineService/bearer(refresh:)``.
public nonisolated struct EngineEndpoint: Sendable, Equatable {
    /// `http://127.0.0.1:<port>/`
    public var httpBase: URL
    /// `ws://127.0.0.1:<port>/`
    public var wsBase: URL
    public var port: UInt16

    public init(host: String = "127.0.0.1", port: UInt16) {
        self.port = port
        httpBase = URL(string: "http://\(host):\(port)/") ?? URL(fileURLWithPath: "/dev/null")
        wsBase = URL(string: "ws://\(host):\(port)/") ?? URL(fileURLWithPath: "/dev/null")
    }
}

/// What the engine process is doing now.
public nonisolated enum EngineState: Sendable, Equatable {
    /// Not running and not wanted (never started, or stopped).
    case stopped
    /// Spawned; waiting for its ready message.
    case starting
    case ready(EngineEndpoint)
    /// It ended or failed to start; it starts again after `after` unless asked sooner.
    case restarting(after: Duration)
    /// It refused to run or failed too many times; the next ``EngineSidecar/start()`` tries again.
    case failed(String)
}

/// The engine as a child process of this app: started on demand, one at a time, restarted with a
/// capped backoff when it ends on its own, and stopped with SIGTERM, then SIGKILL after a grace
/// period. The engine also ends by itself when this app's process ends (its parent changes).
///
/// ```swift
/// let sidecar = EngineSidecar(location: location, stateDirectory: state, telemetry: { consent.allowed })
/// let endpoint = try await sidecar.start()
/// ```
public actor EngineSidecar {
    /// Timing and retry limits; the defaults are the app's.
    public nonisolated struct Limits: Sendable {
        /// How long a start waits for the ready message.
        public var readyDeadline: Duration = .seconds(45)
        /// How long ``EngineSidecar/stop()`` waits after SIGTERM before SIGKILL.
        public var stopGrace: Duration = .seconds(5)
        /// The longest wait between restarts (the waits are 1, 2, 4 ... seconds up to it).
        public var backoffCap: Duration = .seconds(30)
        /// Failures in a row after which the engine is not restarted until asked.
        public var maxFailures = 5
        /// A run this long resets the failure count.
        public var healthyRun: Duration = .seconds(60)
        /// A log larger than this moves to `<log>.1` before a launch.
        public var logRotateBytes = 16 << 20
        /// How long a run with network access waits for the engine's first listener report.
        public var networkReportDeadline: Duration = .seconds(20)

        public init() {}
    }

    public nonisolated let location: EngineLocation
    public nonisolated let stateDirectory: URL
    /// `<state>/logs/engine-sidecar.log`: the engine's stdout and stderr.
    public nonisolated let logPath: URL

    private let limits: Limits
    private let telemetry: @Sendable () -> Bool
    private let baseEnvironment: [String: String]
    private let clock: any Clock<Duration>

    private struct Run {
        let generation: Int
        let pid: pid_t
        let endpoint: EngineEndpoint
        let bootstrap: EngineBootstrap
        /// The read end of the control pipe, kept open for the run's life.
        let control: FileHandle
        let exit: EngineOneShot<EngineExit?>
        var readyAt: ContinuousClock.Instant?
        let tasks: [Task<Void, Never>]
        /// The port of the run's private-network listeners, nil for a loopback-only run.
        let networkListenPort: UInt16?
        /// The run's first `networkListeners` report; nil when the run ended or missed the deadline
        /// first, or has no network access.
        let firstListeners: EngineOneShot<EngineNetworkListeners?>
    }

    private var run: Run? {
        didSet {
            let pid = run?.pid
            livePID.withLock { $0 = pid }
        }
    }
    /// The running engine's process id, for ``terminateForAppExit()`` (the app's quit cannot await).
    private nonisolated let livePID = OSAllocatedUnfairLock<pid_t?>(initialState: nil)
    /// The running engine's process id, nil while none runs.
    public nonisolated var pid: pid_t? { livePID.withLock { $0 } }
    private var starting: Task<EngineEndpoint, any Error>?
    private var restartTask: Task<Void, Never>?
    private var wanted = false
    /// Resolved when a stop in progress has seen the engine end; a start waits for it, so two
    /// engines never hold the state folder at once.
    private var stopping: EngineOneShot<Void>?
    private var failures = 0
    private var generation = 0
    private var state = EngineState.stopped
    private var watchers: [UUID: AsyncStream<EngineState>.Continuation] = [:]
    /// The newest `networkListeners` report of the current run.
    private var latestListeners: EngineNetworkListeners?

    /// - Parameters:
    ///   - location: The engine bundle (``EngineLocation/resolve(bundleResources:environment:allowsOverride:fileExists:)``).
    ///   - stateDirectory: The engine's base folder (``EngineLocation/stateDirectory(tag:applicationSupport:)``).
    ///   - telemetry: Whether the person allows analytics now; read at each launch.
    ///   - environment: The environment the engine starts from (this process's by default).
    ///   - clock: Times the start deadline, the stop grace and the restart waits (a test passes its own).
    ///   - limits: Timing and retry limits.
    public init(location: EngineLocation, stateDirectory: URL, telemetry: @escaping @Sendable () -> Bool,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                clock: any Clock<Duration> = ContinuousClock(), limits: Limits = Limits()) {
        self.location = location
        self.stateDirectory = stateDirectory
        logPath = stateDirectory.appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("engine-sidecar.log", isDirectory: false)
        self.telemetry = telemetry
        baseEnvironment = environment
        self.clock = clock
        self.limits = limits
    }

    // MARK: - Public API

    /// The running engine's endpoint; starts it first when it is not running. Concurrent callers
    /// share one start.
    ///
    /// - Throws: ``EngineLaunchFailure``.
    public func start() async throws -> EngineEndpoint {
        if let stopping { await stopping.value }
        wanted = true
        if let run, run.readyAt != nil { return run.endpoint }
        if let starting { return try await starting.value }
        restartTask?.cancel()
        restartTask = nil
        if case .failed = state { failures = 0 }
        let task = Task { try await self.launch() }
        starting = task
        return try await task.value
    }

    /// Sends SIGTERM to the running engine's process group now, without waiting: for the app's
    /// `applicationWillTerminate`, which cannot await ``stop()``. The engine also ends by itself
    /// when its parent changes, so a missed signal leaves no orphan.
    public nonisolated func terminateForAppExit() {
        guard let pid = livePID.withLock({ $0 }) else { return }
        EngineSpawn.signal(SIGTERM, pid: pid)
    }

    /// Stops the engine and keeps it stopped until the next ``start()``: SIGTERM to its process
    /// group, then SIGKILL after the grace period. Returns once the engine has ended.
    public func stop() async {
        wanted = false
        restartTask?.cancel()
        restartTask = nil
        guard let run else {
            publish(.stopped)
            return
        }
        let pid = run.pid, runGeneration = run.generation, exit = run.exit, grace = limits.stopGrace, clock = clock
        let done = stopping ?? EngineOneShot<Void>()
        stopping = done
        defer {
            if stopping === done { stopping = nil }
            done.resolve(())
        }
        EngineSpawn.signal(SIGTERM, pid: pid)
        let killer = Task {
            do {
                // wakeup-allow: the one bounded grace period of a stop, on the injected clock; cancelled at the exit
                try await clock.sleep(for: grace)
            } catch {
                return
            }
            guard exit.current == nil else { return }
            logger.error("engine ignored SIGTERM for \(String(describing: grace), privacy: .public); SIGKILL")
            EngineSpawn.signal(SIGKILL, pid: pid)
        }
        _ = await exit.value
        killer.cancel()
        // Tools the engine started and left in its group end with it.
        _ = killpg(pid, SIGKILL)
        // Forget the run now, so a start() right after never answers the ended engine's endpoint.
        if let ended = self.run, ended.generation == runGeneration {
            self.run = nil
            for task in ended.tasks { task.cancel() }
        }
        if !wanted { publish(.stopped) }
    }

    /// The engine's states from now on, the current one first. Each caller gets its own stream.
    public func states() -> AsyncStream<EngineState> {
        let (stream, continuation) = AsyncStream<EngineState>.makeStream(bufferingPolicy: .bufferingNewest(8))
        let id = UUID()
        watchers[id] = continuation
        continuation.yield(state)
        // task-owner: one hop to drop this watcher; it ends at once
        continuation.onTermination = { _ in Task { await self.unwatch(id) } }
        return stream
    }

    /// The current state.
    public var currentState: EngineState { state }

    /// Stops the running engine and starts it again (a changed network access setting takes
    /// effect at launch). Returns the new run's endpoint.
    ///
    /// - Throws: ``EngineLaunchFailure``.
    public func restart() async throws -> EngineEndpoint {
        await stop()
        return try await start()
    }

    // MARK: - Network access

    /// What the current run listens on beyond loopback: the port it was asked for (nil: loopback
    /// only) and its latest listener report, waiting for the first report of a run that has none
    /// yet (bounded by ``Limits/networkReportDeadline``). Starts the engine when it is not running.
    func networkListeners() async throws -> (requestedPort: UInt16?, listeners: EngineNetworkListeners?) {
        _ = try await start()
        guard let run else { return (nil, nil) }
        guard let port = run.networkListenPort else { return (nil, nil) }
        let first = await run.firstListeners.value
        let latest = self.run?.generation == run.generation ? (latestListeners ?? first) : nil
        return (port, latest)
    }

    /// Asks a run with network access to read this Mac's addresses again (SIGHUP to the engine
    /// only, never its group): after a network change, so a new Wi-Fi network or address is
    /// listened on without a restart. A loopback-only run has no SIGHUP handler, so it is never sent one.
    func refreshNetworkListeners() {
        guard let run, run.readyAt != nil, run.networkListenPort != nil else { return }
        _ = kill(run.pid, SIGHUP)
    }

    private func recordListeners(_ listeners: EngineNetworkListeners, generation: Int) {
        guard let run, run.generation == generation else { return }
        latestListeners = listeners
        run.firstListeners.resolve(listeners)
    }

    // MARK: - Module API

    /// What a token exchange needs: the ready run's endpoint, a desktop token for now, and the
    /// run's generation (a bearer from an older generation is not valid on this run).
    func credentials() async throws -> (endpoint: EngineEndpoint, token: String, generation: Int) {
        let endpoint = try await start()
        guard let run, run.readyAt != nil else { throw EngineLaunchFailure.exitedBeforeReady(nil, logPath: logPath.path) }
        return (endpoint, run.bootstrap.token(at: Date()), run.generation)
    }

    /// The generation of the ready run, nil when none is ready.
    var readyGeneration: Int? { run?.readyAt == nil ? nil : run?.generation }

    // MARK: - Launch

    private func launch() async throws -> EngineEndpoint {
        defer { starting = nil }
        publish(.starting)
        do throws(EngineLaunchFailure) {
            return try await launchOnce()
        } catch {
            let failure = error
            if !wanted {
                publish(.stopped)
                throw EngineLaunchFailure.stopped
            }
            if case .refused = failure {
                publish(.failed(failure.description))
                throw failure
            }
            failures += 1
            logger.error("engine start failed (\(self.failures, privacy: .public) in a row): \(failure.description, privacy: .public)")
            guard failures < limits.maxFailures else {
                publish(.failed(failure.description))
                throw EngineLaunchFailure.gaveUp(logPath: logPath.path)
            }
            scheduleRestart()
            throw failure
        }
    }

    private func launchOnce() async throws(EngineLaunchFailure) -> EngineEndpoint {
        // A stop() that ran between start() and this task leaves nothing to spawn.
        guard wanted else { throw .stopped }
        try EngineSpawn.makePrivateDirectory(stateDirectory)
        try EngineSpawn.makePrivateDirectory(logPath.deletingLastPathComponent())
        rotateLog()
        let port = try EngineSpawn.freeLoopbackPort()
        // Network access is off unless the person turned it on for this build (its state folder).
        let networkListenPort = EngineNetworkSettings.load(stateDirectory: stateDirectory).listenPort
        let bootstrap = EngineBootstrap(port: port, home: stateDirectory, networkListenPort: networkListenPort)
        let line: Data
        do {
            line = try bootstrap.line(at: Date())
        } catch {
            throw .spawn("bootstrap encoding: \(error.localizedDescription)")
        }
        let environment = EngineEnvironment.child(base: baseEnvironment, home: stateDirectory, telemetry: telemetry())
        let process = try EngineSpawn.spawn(location: location, bootstrapLine: line, environment: environment, logPath: logPath)

        generation += 1
        let runGeneration = generation, pid = process.pid, log = logPath.path
        let ready = EngineOneShot<EngineLaunchFailure?>()
        let exit = EngineOneShot<EngineExit?>()
        let firstListeners = EngineOneShot<EngineNetworkListeners?>()
        if networkListenPort == nil { firstListeners.resolve(nil) }
        latestListeners = nil
        let (messages, stopMessages) = EngineControlChannel.messages(from: process.control)
        // Reads every control message for the run's whole life, so the engine never fills the pipe.
        let control = Task {
            for await message in messages {
                if message.type == EngineControlMessage.serverReady {
                    ready.resolve(nil)
                } else if let listeners = message.networkListeners {
                    await self.recordListeners(listeners, generation: runGeneration)
                } else {
                    logger.debug("engine control message \(message.type, privacy: .public)")
                }
            }
        }
        let watcher = Task {
            let status = await EngineSpawn.exit(of: pid)
            exit.resolve(status)
            firstListeners.resolve(nil)
            stopMessages()
            if let status, status.isRefusal {
                ready.resolve(.refused(status, logPath: log))
            } else {
                ready.resolve(.exitedBeforeReady(status, logPath: log))
            }
            await self.exited(generation: runGeneration, status: status)
        }
        let deadline = limits.readyDeadline, clock = clock
        let timer = Task {
            do {
                // wakeup-allow: the start's one deadline, on the injected clock; cancelled once the start answers
                try await clock.sleep(for: deadline)
            } catch {
                return
            }
            ready.resolve(.notReady(logPath: log))
        }
        let reportDeadline = limits.networkReportDeadline
        let reportTimer = Task {
            guard networkListenPort != nil else { return }
            do {
                // wakeup-allow: the one bound on the first listener report, on the injected clock; cancelled with the run
                try await clock.sleep(for: reportDeadline)
            } catch {
                return
            }
            firstListeners.resolve(nil)
        }
        let endpoint = EngineEndpoint(port: port)
        run = Run(generation: runGeneration, pid: pid, endpoint: endpoint, bootstrap: bootstrap, control: process.control,
                  exit: exit, readyAt: nil, tasks: [control, watcher, timer, reportTimer],
                  networkListenPort: networkListenPort, firstListeners: firstListeners)

        let outcome = await ready.value
        timer.cancel()
        if let failure = outcome {
            // A start that missed its deadline leaves no half-started engine behind. The run is
            // forgotten now, so a restart never waits for this one's reap; the watcher still reaps it.
            if case .notReady = failure { EngineSpawn.signal(SIGKILL, pid: pid) }
            if run?.generation == runGeneration {
                run?.tasks.forEach { $0.cancel() }
                run = nil
            }
            throw failure
        }
        guard wanted, run?.generation == runGeneration else {
            EngineSpawn.signal(SIGTERM, pid: pid)
            throw .stopped
        }
        run?.readyAt = .now
        logger.info("engine ready pid=\(pid, privacy: .public) port=\(port, privacy: .public)")
        publish(.ready(endpoint))
        return endpoint
    }

    /// The run of `generation` ended with `status`.
    private func exited(generation: Int, status: EngineExit?) {
        guard let ended = run, ended.generation == generation else { return }
        run = nil
        for task in ended.tasks { task.cancel() }
        logger.info("engine pid=\(ended.pid, privacy: .public) ended: \(status?.description ?? "unknown", privacy: .public)")
        guard wanted else {
            publish(.stopped)
            return
        }
        // An engine that never got ready is the start's failure; launch() decides about it.
        guard let readyAt = ended.readyAt else { return }
        if let status, status.isRefusal {
            publish(.failed(EngineLaunchFailure.refused(status, logPath: logPath.path).description))
            return
        }
        if ContinuousClock.now - readyAt >= limits.healthyRun { failures = 0 }
        failures += 1
        guard failures < limits.maxFailures else {
            publish(.failed(EngineLaunchFailure.gaveUp(logPath: logPath.path).description))
            return
        }
        scheduleRestart()
    }

    private func scheduleRestart() {
        let exponent = min(max(failures - 1, 0), 10)
        let delay = min(limits.backoffCap, .seconds(1 << exponent))
        publish(.restarting(after: delay))
        restartTask?.cancel()
        let clock = clock
        restartTask = Task {
            do {
                // wakeup-allow: the backoff after a failure, on the injected clock; a start() cancels it
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            await self.restartAfterBackoff()
        }
    }

    private func restartAfterBackoff() async {
        restartTask = nil
        guard wanted, starting == nil else { return }
        _ = try? await start()
    }

    // MARK: - Helpers

    private func publish(_ next: EngineState) {
        guard next != state else { return }
        state = next
        for watcher in watchers.values { watcher.yield(next) }
    }

    private func unwatch(_ id: UUID) {
        watchers[id] = nil
    }

    /// Moves a large log to `<log>.1` (one old log kept) so the log never grows without bound.
    private func rotateLog() {
        let path = logPath.path
        guard let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int,
              size > limits.logRotateBytes else { return }
        let old = path + ".1"
        try? FileManager.default.removeItem(atPath: old)
        try? FileManager.default.moveItem(atPath: path, toPath: old)
    }
}
