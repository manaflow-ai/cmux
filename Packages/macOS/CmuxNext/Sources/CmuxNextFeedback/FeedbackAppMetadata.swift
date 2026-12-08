public import AppKit
import Darwin

/// What the report says about the app and the Mac, the same fields cmux Classic sends, plus `buildType`
/// (`next`), which the route stamps into the email's subject so a NEXT report reads apart from a Classic one.
public nonisolated struct FeedbackAppMetadata: Sendable, Equatable {
    public var buildType: String
    public var appVersion: String
    public var appBuild: String
    public var appCommit: String
    public var bundleIdentifier: String
    public var osVersion: String
    public var localeIdentifier: String
    public var hardwareModel: String
    public var chip: String
    public var memoryGB: String
    public var architecture: String
    public var displayInfo: String

    public init(buildType: String = "next", appVersion: String = "", appBuild: String = "", appCommit: String = "",
                bundleIdentifier: String = "", osVersion: String = "", localeIdentifier: String = "",
                hardwareModel: String = "", chip: String = "", memoryGB: String = "", architecture: String = "",
                displayInfo: String = "") {
        self.buildType = buildType
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.appCommit = appCommit
        self.bundleIdentifier = bundleIdentifier
        self.osVersion = osVersion
        self.localeIdentifier = localeIdentifier
        self.hardwareModel = hardwareModel
        self.chip = chip
        self.memoryGB = memoryGB
        self.architecture = architecture
        self.displayInfo = displayInfo
    }

    /// The form fields in the order Classic sends them (`buildType` first).
    var fields: [(name: String, value: String)] {
        [("buildType", buildType), ("appVersion", appVersion), ("appBuild", appBuild), ("appCommit", appCommit),
         ("bundleIdentifier", bundleIdentifier), ("osVersion", osVersion), ("locale", localeIdentifier),
         ("hardwareModel", hardwareModel), ("chip", chip), ("memoryGB", memoryGB), ("architecture", architecture),
         ("displayInfo", displayInfo)]
    }

    /// This app and this Mac. Main actor: it reads `NSScreen.screens`.
    @MainActor
    public static func current(bundle: Bundle = .main, processInfo: ProcessInfo = .processInfo) -> FeedbackAppMetadata {
        let info = bundle.infoDictionary ?? [:]
        let commit = (info["CMUXCommit"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? processInfo.environment["CMUX_COMMIT"]
        return FeedbackAppMetadata(
            appVersion: info["CFBundleShortVersionString"] as? String ?? "",
            appBuild: info["CFBundleVersion"] as? String ?? "",
            appCommit: commit ?? "",
            bundleIdentifier: bundle.bundleIdentifier ?? "",
            osVersion: processInfo.operatingSystemVersionString,
            localeIdentifier: Locale.preferredLanguages.first ?? Locale.current.identifier,
            hardwareModel: sysctlString("hw.model") ?? "",
            chip: sysctlString("machdep.cpu.brand_string") ?? "",
            memoryGB: "\(processInfo.physicalMemory / (1_024 * 1_024 * 1_024)) GB",
            architecture: architectureName,
            displayInfo: displayDescription(NSScreen.screens.map { ($0.frame.size, $0.backingScaleFactor) })
        )
    }

    /// "2 displays, 1512x982 @2x; 2560x1440 @1x", as Classic writes it.
    static func displayDescription(_ screens: [(size: CGSize, scale: CGFloat)]) -> String {
        let each = screens.map { "\(Int($0.size.width))x\(Int($0.size.height)) @\(Int($0.scale))x" }
        return "\(screens.count) display\(screens.count == 1 ? "" : "s"), \(each.joined(separator: "; "))"
    }

    private static var architectureName: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
