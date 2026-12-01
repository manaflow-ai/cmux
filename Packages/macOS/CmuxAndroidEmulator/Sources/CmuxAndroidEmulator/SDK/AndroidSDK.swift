import Foundation

/// Locates the Android SDK tools cmux drives: `emulator` and `adb`.
public struct AndroidSDK: Sendable, Equatable {
    public var root: URL

    public init(root: URL) {
        self.root = root
    }

    public var emulatorURL: URL { root.appending(path: "emulator/emulator") }
    public var adbURL: URL { root.appending(path: "platform-tools/adb") }

    /// The SDK named by `ANDROID_HOME` / `ANDROID_SDK_ROOT`, else Android Studio's default location.
    public static func locate(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileExists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> AndroidSDK? {
        var candidates: [URL] = []
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let value = environment[key], !value.isEmpty {
                candidates.append(URL(fileURLWithPath: (value as NSString).expandingTildeInPath))
            }
        }
        candidates.append(homeDirectory.appending(path: "Library/Android/sdk"))
        return candidates
            .map(AndroidSDK.init(root:))
            .first { fileExists($0.emulatorURL.path) }
    }
}

/// An Android Virtual Device defined in `~/.android/avd`.
public struct AndroidVirtualDevice: Sendable, Equatable, Identifiable, Codable {
    /// The AVD id passed to `emulator -avd`, e.g. `Pixel_10_Pro`.
    public var id: String
    /// Human-readable name from `avd.ini.displayname`, e.g. `Pixel 10 Pro`.
    public var displayName: String
    public var apiLevel: String?

    public init(id: String, displayName: String, apiLevel: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.apiLevel = apiLevel
    }

    /// Lists AVDs from the AVD home (`ANDROID_AVD_HOME`, else `~/.android/avd`).
    public static func list(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [AndroidVirtualDevice] {
        let avdHome: URL
        if let custom = environment["ANDROID_AVD_HOME"], !custom.isEmpty {
            avdHome = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        } else {
            avdHome = homeDirectory.appending(path: ".android/avd")
        }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: avdHome.path) else { return [] }
        return entries
            .filter { $0.hasSuffix(".ini") }
            .compactMap { entry -> AndroidVirtualDevice? in
                let id = String(entry.dropLast(4))
                let pointer = (try? String(contentsOf: avdHome.appending(path: entry), encoding: .utf8))
                    .map(KeyValueINI.parse) ?? [:]
                let directory = pointer["path"].map { URL(fileURLWithPath: $0) }
                    ?? avdHome.appending(path: "\(id).avd")
                let config = (try? String(contentsOf: directory.appending(path: "config.ini"), encoding: .utf8))
                    .map(KeyValueINI.parse) ?? [:]
                guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
                let api = config["image.sysdir.1"].flatMap(Self.apiLevel(fromSystemImagePath:))
                    ?? pointer["target"].map { $0.replacingOccurrences(of: "android-", with: "") }
                return AndroidVirtualDevice(
                    id: id,
                    displayName: config["avd.ini.displayname"] ?? id.replacingOccurrences(of: "_", with: " "),
                    apiLevel: api
                )
            }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// `system-images/android-37.1/google_apis/arm64-v8a/` → `37.1`.
    static func apiLevel(fromSystemImagePath path: String) -> String? {
        path.split(separator: "/")
            .first { $0.hasPrefix("android-") }
            .map { String($0.dropFirst("android-".count)) }
    }
}

/// `key=value` files used by the emulator (AVD config, discovery files).
enum KeyValueINI {
    static func parse(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<eq].trimmingCharacters(in: .whitespaces)
            let value = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            result[key] = value
        }
        return result
    }
}
