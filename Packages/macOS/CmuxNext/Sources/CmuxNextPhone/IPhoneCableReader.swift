import CmuxNextCompat
public import CmuxNextWakeups
public import Foundation

/// Reads Cable's checks for one phone (``IPhoneConnectionRules/Readings``): whether Xcode's CoreDevice framework is
/// installed (a files lane), and `devicectl`'s answers (child processes, awaited off the main thread): its version, the
/// phone's details (Developer Mode, its capabilities), its developer disk image, and, when the details can't be read,
/// the device list's capabilities. Nothing here waits on a timer: each read runs once, when the status is read.
public struct IPhoneCableReader: Sendable {
    /// Installed by Xcode's first launch (with its other components).
    public static let coreDeviceFramework = URL(fileURLWithPath: "/Library/Developer/PrivateFrameworks/CoreDevice.framework")

    private let runner: any PhoneCommandRunning
    private let work: BackgroundWork
    private let framework: URL

    /// - Parameters:
    ///   - runner: runs `xcrun devicectl` on the app's Xcode (the same `DEVELOPER_DIR` the phone backend uses).
    ///   - work: the app's blocking-work lanes, for the framework's folder.
    public init(runner: any PhoneCommandRunning, work: BackgroundWork, framework: URL = Self.coreDeviceFramework) {
        self.runner = runner
        self.work = work
        self.framework = framework
    }

    /// The readings for `udid` (nil: no real iPhone connected). `trusted` and `developerMode` are lockdown's answers
    /// the Bluetooth status already read; an untrusted or absent phone is not asked anything.
    public func read(udid: String?, trusted: Bool?, developerMode: Bool?) async -> IPhoneConnectionRules.Readings {
        var readings = IPhoneConnectionRules.Readings()
        readings.udid = udid
        readings.trusted = udid == nil ? false : trusted
        readings.lockdownDeveloperMode = developerMode
        async let exists = frameworkExists()
        async let version = output(["devicectl", "--version"], deadline: .seconds(10))
        guard let udid, trusted != false else {
            readings.coreDeviceFramework = await exists
            readings.devicectlVersion = await version
            return readings
        }
        async let details = output(["devicectl", "device", "info", "details", "--device", udid, "--json-output", "-", "--quiet"])
        async let ddi = output(["devicectl", "device", "info", "ddiServices", "--device", udid, "--json-output", "-", "--quiet"])
        readings.coreDeviceFramework = await exists
        readings.devicectlVersion = await version
        readings.details = await details
        readings.ddiServices = await ddi
        if readings.details == nil {
            // A phone whose details can't be read still shows its capabilities in the list.
            readings.list = await output(["devicectl", "list", "devices", "--json-output", "-", "--quiet"])
        }
        return readings
    }

    private func frameworkExists() async -> Bool {
        let path = framework.path
        return (try? await work.run(.userVisible, mayBlock: .files) { FileManager.checked.fileExists(atPath: path) }) ?? false
    }

    /// The command's stdout when it exited 0; nil otherwise.
    private func output(_ arguments: [String], deadline: Duration = .seconds(20)) async -> String? {
        guard let result = try? await runner.run(arguments, stdin: nil, deadline: deadline), result.status == 0 else { return nil }
        return String(decoding: result.stdout, as: UTF8.self)
    }
}
