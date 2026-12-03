import Darwin
import Foundation

/// Boots AVDs headless with a gRPC endpoint so cmux can render and drive them.
public struct AndroidEmulatorLauncher: Sendable {
    public struct Options: Sendable, Equatable {
        /// Discard all changes on exit and allow a second instance of an AVD that is already running.
        public var readOnly = false
        public var coldBoot = false
        public var noAudio = true
        /// Forwarded as `-dns-server`, e.g. to resolve VPN-only hosts.
        public var dnsServers: [String] = []
        /// The emulator exits by itself after this long without gRPC traffic, so an emulator
        /// orphaned by a crash or force-quit cannot linger. Panes send a heartbeat well inside it.
        public var idleTimeoutSeconds: Int? = AndroidEmulatorLauncher.defaultIdleTimeoutSeconds
        /// Emulator `-gpu` mode; `host` renders on the Mac's GPU.
        public var gpu = "host"

        public init(
            readOnly: Bool = false,
            coldBoot: Bool = false,
            noAudio: Bool = true,
            dnsServers: [String] = [],
            idleTimeoutSeconds: Int? = AndroidEmulatorLauncher.defaultIdleTimeoutSeconds
        ) {
            self.readOnly = readOnly
            self.coldBoot = coldBoot
            self.noAudio = noAudio
            self.dnsServers = dnsServers
            self.idleTimeoutSeconds = idleTimeoutSeconds
        }
    }

    public enum LaunchError: Error, CustomStringConvertible, Equatable {
        case sdkNotFound
        case noFreePorts
        case exitedEarly(status: Int32, log: String)
        case timedOut(avd: String)

        public var description: String {
            switch self {
            case .sdkNotFound:
                return "Android SDK not found. Set ANDROID_HOME or install Android Studio."
            case .noFreePorts:
                return "No free emulator console/gRPC ports."
            case let .exitedEarly(status, log):
                return "Emulator exited with status \(status).\n\(log)"
            case let .timedOut(avd):
                return "Timed out waiting for \(avd) to expose its gRPC endpoint."
            }
        }
    }

    /// Idle shutdown for emulators cmux boots; see `Options.idleTimeoutSeconds`.
    public static let defaultIdleTimeoutSeconds = 300
    /// How often a connected pane touches the gRPC endpoint to stay inside the idle timeout.
    public static let heartbeatInterval: Duration = .seconds(60)

    public let sdk: AndroidSDK

    public init(sdk: AndroidSDK) {
        self.sdk = sdk
    }

    /// Emulator console ports are even numbers in 5554...5682; adb uses console+1.
    static func chooseConsolePort(taken: Set<Int>, isFree: (Int) -> Bool) -> Int? {
        stride(from: 5554, through: 5682, by: 2).first { port in
            !taken.contains(port) && !taken.contains(port + 1) && isFree(port) && isFree(port + 1)
        }
    }

    static func chooseGRPCPort(taken: Set<Int>, isFree: (Int) -> Bool) -> Int? {
        (8554...8700).first { !taken.contains($0) && isFree($0) }
    }

    static func arguments(avdID: String, consolePort: Int, grpcPort: Int, options: Options) -> [String] {
        // `-qt-hide-window` (what Android Studio's embedded emulator uses) keeps host-GPU
        // rendering; `-no-window` forces software rendering (lavapipe/SwANGLE), which measured
        // 35 fps with 18–27 ms p90 frame latency versus 56 fps and ~4 ms on the host GPU.
        var args = [
            "-avd", avdID,
            "-qt-hide-window",
            "-gpu", options.gpu,
            "-port", String(consolePort),
            "-grpc", String(grpcPort),
            "-grpc-use-token",
            "-no-boot-anim",
        ]
        if options.readOnly { args += ["-read-only", "-no-snapshot-save"] }
        if options.coldBoot { args.append("-no-snapshot-load") }
        if options.noAudio { args.append("-no-audio") }
        if !options.dnsServers.isEmpty { args += ["-dns-server", options.dnsServers.joined(separator: ",")] }
        if let idle = options.idleTimeoutSeconds, idle > 0 { args += ["-idle-grpc-timeout", String(idle)] }
        return args
    }

    /// Starts `avdID` headless and returns once its discovery file advertises gRPC.
    /// Booting Android itself continues afterwards; use `AndroidEmulatorController.waitUntilBooted`.
    public func launch(
        avdID: String,
        options: Options = Options(),
        timeout: Duration = .seconds(90)
    ) async throws -> (process: Process, emulator: RunningEmulator) {
        // Concurrent launches would otherwise all see the same ports as free: neither has a
        // discovery file nor a bound socket yet. Reserve the pair until this launch resolves.
        let running = RunningEmulator.discover()
        guard let (console, grpc) = PortReservations.shared.reserve(choosing: { reserved in
            let taken = reserved.union(running.flatMap { [$0.consolePort, $0.consolePort + 1, $0.grpcPort] })
            guard let console = Self.chooseConsolePort(taken: taken, isFree: Self.isPortFree),
                  let grpc = Self.chooseGRPCPort(taken: taken.union([console, console + 1]), isFree: Self.isPortFree)
            else { return nil }
            return (console, grpc)
        }) else { throw LaunchError.noFreePorts }
        defer { PortReservations.shared.release([console, console + 1, grpc]) }

        let process = Process()
        process.executableURL = sdk.emulatorURL
        process.arguments = Self.arguments(avdID: avdID, consolePort: console, grpcPort: grpc, options: options)
        let log = Pipe()
        process.standardOutput = log
        process.standardError = log
        let logBuffer = LogBuffer()
        // Drains output for the emulator's whole life so it never blocks on a full pipe, and
        // uninstalls itself at EOF (Foundation keeps firing on a closed pipe otherwise).
        log.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
            } else {
                logBuffer.append(chunk)
            }
        }
        try process.run()

        // Ours only if it registered on the ports reserved for this launch *and* runs this AVD.
        let isThisLaunch: (RunningEmulator) -> Bool = {
            $0.grpcPort == grpc && $0.consolePort == console && $0.avdID == avdID
        }
        do {
            let clock = ContinuousClock()
            let deadline = clock.now + timeout
            while clock.now < deadline {
                if !process.isRunning {
                    throw LaunchError.exitedEarly(status: process.terminationStatus, log: logBuffer.tail())
                }
                if let emulator = RunningEmulator.discover().first(where: isThisLaunch) {
                    return (process, emulator)
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw LaunchError.timedOut(avd: avdID)
        } catch {
            // Cancelled, timed out or failed: never leave an unowned VM behind.
            log.fileHandleForReading.readabilityHandler = nil
            if process.isRunning { process.terminate() }
            // The launcher spawns the VM as a separate process; stop it too if it already
            // registered for this launch.
            let orphan = RunningEmulator.discover().first(where: isThisLaunch)
            if let orphan { kill(orphan.pid, SIGTERM) }
            // Return only once both are gone, so a caller tracking this launch (quit) never
            // finishes while the VM still runs. Unstructured so cancellation cannot cut it short.
            let launcherPID = process.processIdentifier
            await Task {
                await Self.waitForExit(of: [launcherPID] + [orphan?.pid].compactMap { $0 }, grace: .seconds(3))
            }.value
            throw error
        }
    }

    /// Waits for every pid to exit, sending SIGKILL to any still alive after `grace`.
    static func waitForExit(of pids: [Int32], grace: Duration) async {
        func alive() -> [Int32] { pids.filter { kill($0, 0) == 0 } }
        let deadline = ContinuousClock.now + grace
        while !alive().isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let survivors = alive()
        guard !survivors.isEmpty else { return }
        survivors.forEach { kill($0, SIGKILL) }
        let killDeadline = ContinuousClock.now + .seconds(1)
        while !alive().isEmpty, ContinuousClock.now < killDeadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    static func isPortFree(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}

/// In-process reservations of console/gRPC ports for launches still in flight.
final class PortReservations: @unchecked Sendable {
    static let shared = PortReservations()
    private let lock = NSLock()
    private var reserved: Set<Int> = []

    /// Atomically picks ports with `choosing` (given the current reservations) and reserves them.
    func reserve(choosing: (Set<Int>) -> (Int, Int)?) -> (Int, Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let (console, grpc) = choosing(reserved) else { return nil }
        reserved.formUnion([console, console + 1, grpc])
        return (console, grpc)
    }

    func release(_ ports: [Int]) {
        lock.lock()
        reserved.subtract(ports)
        lock.unlock()
    }
}

/// Thread-safe ring of recent emulator output, for launch-failure diagnostics.
final class LogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private let limit = 16 * 1024

    func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        data.append(chunk)
        if data.count > limit { data.removeFirst(data.count - limit) }
        lock.unlock()
    }

    func tail() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
