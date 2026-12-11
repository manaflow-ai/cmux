import CmuxNextCompat
public import Foundation

/// What `devicectl device info details` says about one phone, as far as the xctest driver cares.
public struct XCTestPhoneState: Sendable, Hashable {
    public var paired: Bool
    public var developerMode: Bool
    /// The phone's end of the CoreDevice tunnel (an IPv6 literal), when the tunnel is up.
    public var tunnelAddress: String?
    /// "wired" or "localNetwork".
    public var transport: String

    public init(paired: Bool, developerMode: Bool, tunnelAddress: String?, transport: String) {
        self.paired = paired
        self.developerMode = developerMode
        self.tunnelAddress = tunnelAddress
        self.transport = transport
    }

    /// Reads `xcrun devicectl device info details --device UDID --json-output -`.
    public static func parse(devicectlDetails json: Data) throws -> XCTestPhoneState {
        guard let root = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let result = root["result"] as? [String: Any] else {
            throw PhoneError.unreadable(what: "the iPhone's details")
        }
        let connection = result["connectionProperties"] as? [String: Any] ?? [:]
        let device = result["deviceProperties"] as? [String: Any] ?? [:]
        let tunnel = connection["tunnelState"] as? String == "connected" ? connection["tunnelIPAddress"] as? String : nil
        return XCTestPhoneState(
            paired: connection["pairingState"] as? String == "paired",
            developerMode: device["developerModeStatus"] as? String == "enabled",
            tunnelAddress: tunnel.flatMap { $0.isEmpty ? nil : $0 },
            transport: connection["transportType"] as? String ?? ""
        )
    }
}

/// One-time setup steps, in the words people see (Localizable.xcstrings). Agents get the same sentence.
enum XCTestSetupStep {
    static var developerMode: String {
        t("phone.xctest.developerMode",
          "Turn on Developer Mode on this iPhone: Settings > Privacy & Security > Developer Mode, then restart it.")
    }
    static var trustMac: String { t("phone.xctest.trustMac", "Unlock this iPhone and tap Trust to pair it with this Mac.") }
    static var installDriver: String { t("phone.xctest.install", "Install the cmux driver for this iPhone.") }
    static var trustDeveloper: String {
        t("phone.xctest.trustDeveloper",
          "On this iPhone, open Settings > General > VPN & Device Management and trust the cmux developer.")
    }
    static var unlock: String { t("phone.xctest.unlock", "Unlock this iPhone, then try again.") }
    static var automation: String {
        t("phone.xctest.automation",
          "Unlock this iPhone, turn on Settings > Developer > Enable UI Automation, and enter the passcode if it asks.")
    }
    static var notConnected: String { t("phone.xctest.notConnected", "Connect this iPhone to the Mac with a cable.") }

    /// The step a failed runner start asks for, from what xcodebuild printed; nil when it names none.
    static func step(forStartFailure log: String) -> String? {
        if log.contains("not trusted") || log.contains("explicitly trusted by the user") { return trustDeveloper }
        if log.contains("Developer Mode") { return developerMode }
        if log.contains("enabling automation mode") || log.contains("UI Automation") { return automation }
        if log.contains("is locked") || log.contains("passcode") { return unlock }
        if log.contains("not paired") || log.contains("pairing") { return trustMac }
        return nil
    }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}

/// The signed runner build (cmux-next-ios/PhoneDriverRunner, `scripts/build.sh`): its `.xctestrun` file.
public struct XCTestRunnerBuild: Sendable {
    public let xctestrun: URL?

    public init(xctestrun: URL?) { self.xctestrun = xctestrun }

    /// Blocking (reads the folder): call it on a files lane.
    /// `CMUX_PHONE_DRIVER_XCTESTRUN`, else the newest `.xctestrun` build.sh left in its default output folder.
    public static func installed(environment: [String: String] = ProcessInfo.processInfo.environment,
                                 home: URL = FileManager.default.homeDirectoryForCurrentUser) -> XCTestRunnerBuild {
        let fileManager = FileManager.checked
        if let path = environment["CMUX_PHONE_DRIVER_XCTESTRUN"], fileManager.fileExists(atPath: path) {
            return XCTestRunnerBuild(xctestrun: URL(fileURLWithPath: path))
        }
        let products = home
            .appendingPathComponent("Library/Caches/cmux-phone-driver/build/Build/Products", isDirectory: true)
        let runs = (try? fileManager.contentsOfDirectory(at: products, includingPropertiesForKeys: [.contentModificationDateKey]))?
            .filter { $0.pathExtension == "xctestrun" } ?? []
        let newest = runs.max { a, b in
            let da = (try? a.blockingResourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.blockingResourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
        return XCTestRunnerBuild(xctestrun: newest)
    }

    /// Blocking (reads and writes files): call it on a files lane.
    /// A copy of the `.xctestrun` beside the original (its paths are relative to its folder) whose test target
    /// carries `environment`: how the Mac hands the runner its token and listen addresses.
    public func session(environment: [String: String], name: String) throws -> URL {
        guard let xctestrun else { throw PhoneError.unreadable(what: "the cmux driver build") }
        let data = try Data(blockingContentsOf: xctestrun)
        guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw PhoneError.unreadable(what: "the cmux driver build")
        }
        func addEnvironment(_ target: inout [String: Any]) {
            for key in ["EnvironmentVariables", "TestingEnvironmentVariables"] {
                var values = target[key] as? [String: String] ?? [:]
                values.merge(environment) { $1 }
                target[key] = values
            }
        }
        if var configurations = plist["TestConfigurations"] as? [[String: Any]] {
            // Format version 2: TestConfigurations[].TestTargets[].
            for c in configurations.indices {
                var targets = configurations[c]["TestTargets"] as? [[String: Any]] ?? []
                for t in targets.indices { addEnvironment(&targets[t]) }
                configurations[c]["TestTargets"] = targets
            }
            plist["TestConfigurations"] = configurations
        } else {
            // Format version 1: one top-level key per test target.
            for (key, value) in plist where key != "__xctestrun_metadata__" {
                guard var target = value as? [String: Any] else { continue }
                addEnvironment(&target)
                plist[key] = target
            }
        }
        let out = xctestrun.deletingLastPathComponent().appendingPathComponent("cmux-session-\(name).xctestrun")
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).blockingWrite(to: out, options: .atomic)
        try FileManager.checked.setAttributes([.posixPermissions: 0o600], ofItemAtPath: out.path)
        return out
    }
}
