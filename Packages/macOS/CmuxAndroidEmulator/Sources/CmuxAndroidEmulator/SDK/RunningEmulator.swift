import Darwin
import Foundation

/// An emulator process that is currently running, discovered from the emulator's own
/// discovery files (`…/avd/running/pid_<pid>.ini`). These are the same files Android Studio
/// reads to attach its "Running Devices" panel.
public struct RunningEmulator: Sendable, Equatable, Identifiable, Codable {
    public var pid: Int32
    public var avdID: String
    public var avdName: String
    public var grpcPort: Int
    /// Console port; the adb serial is `emulator-<consolePort>`.
    public var consolePort: Int
    /// Bearer token when the emulator was started with `-grpc-use-token`.
    public var grpcToken: String?

    public var id: Int32 { pid }

    static let unknownAVDPrefix = "unknown-avd:"

    /// False when the discovery record named no AVD and `avdID` is a placeholder.
    public var hasKnownAVD: Bool { !avdID.hasPrefix(Self.unknownAVDPrefix) }

    /// The running instance of `avdID`, for automatic attachment. Never matches an
    /// emulator whose AVD is unknown, even by its placeholder ID.
    public static func instance(of avdID: String, in emulators: [RunningEmulator]) -> RunningEmulator? {
        emulators.first { $0.hasKnownAVD && $0.avdID == avdID }
    }
    public var adbSerial: String { "emulator-\(consolePort)" }

    public init(pid: Int32, avdID: String, avdName: String, grpcPort: Int, consolePort: Int, grpcToken: String?) {
        self.pid = pid
        self.avdID = avdID
        self.avdName = avdName
        self.grpcPort = grpcPort
        self.consolePort = consolePort
        self.grpcToken = grpcToken
    }

    /// Parses one discovery file. Returns nil when it lacks a gRPC port (gRPC disabled).
    static func parse(discoveryFile text: String, pid: Int32) -> RunningEmulator? {
        let values = KeyValueINI(text)
        guard let grpc = values["grpc.port"].flatMap(Int.init),
              let console = values["port.serial"].flatMap(Int.init),
              pid > 0,
              (1...65_535).contains(grpc),
              // The adb port is the console port + 1, so both must be valid TCP ports.
              (1...65_534).contains(console) else { return nil }
        let token = values["grpc.token"].flatMap { $0.isEmpty ? nil : $0 }
        return RunningEmulator(
            pid: pid,
            // Without `avd.id` the AVD is unknown. A display name could equal another AVD's
            // ID, so use a placeholder no AVD ID can match (they never contain ":"); the
            // emulator is then attachable only explicitly, never by ID.
            avdID: values["avd.id"].flatMap { $0.isEmpty ? nil : $0 } ?? "\(unknownAVDPrefix)\(pid)",
            avdName: values["avd.name"] ?? values["avd.id"] ?? "Android Emulator",
            grpcPort: grpc,
            consolePort: console,
            grpcToken: token
        )
    }

    /// Directories the emulator writes discovery files into on macOS.
    public static func discoveryDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        var dirs: [URL] = []
        if let custom = environment["ANDROID_EMULATOR_HOME"], !custom.isEmpty {
            dirs.append(URL(fileURLWithPath: (custom as NSString).expandingTildeInPath).appending(path: "avd/running"))
        }
        dirs.append(homeDirectory.appending(path: "Library/Caches/TemporaryItems/avd/running"))
        return dirs
    }

    /// Lists running emulators with a live process and a gRPC endpoint.
    public static func discover(
        directories: [URL] = discoveryDirectories(),
        isAlive: (Int32) -> Bool = { kill($0, 0) == 0 }
    ) -> [RunningEmulator] {
        var found: [Int32: RunningEmulator] = [:]
        for dir in directories {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { continue }
            for entry in entries where entry.hasPrefix("pid_") && entry.hasSuffix(".ini") {
                guard let pid = Int32(entry.dropFirst(4).dropLast(4)), isAlive(pid),
                      let text = try? String(contentsOf: dir.appending(path: entry), encoding: .utf8),
                      let emulator = parse(discoveryFile: text, pid: pid) else { continue }
                found[pid] = emulator
            }
        }
        return found.values.sorted { $0.consolePort < $1.consolePort }
    }
}
