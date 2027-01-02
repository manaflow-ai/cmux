import CmuxNextActions
@testable import CmuxNextControl
import CmuxNextDesign
import CmuxNextSettings
import Foundation
import Testing

@Suite struct ControlServiceAccessModeTests {

    @MainActor @Test func restartingAppliesTheLatestSocketMode() async throws {
        let socketPath = temporarySocketPath()
        let configURL = URL(fileURLWithPath: socketPath + ".json")
        defer { try? FileManager.default.removeItem(at: configURL) }
        let registry = ActionRegistry(catalog: [])
        let settings = SettingsController(
            registry: registry, design: DesignSettings(), fileURL: configURL,
            managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: []
        )
        defer { settings.stop() }

        func saveMode(_ mode: String) async throws {
            try Data("{\"automation\":{\"socketControlMode\":\"\(mode)\"}}".utf8).write(to: configURL, options: .atomic)
            await settings.reload()
            #expect(settings.snapshot.root.value(at: ["automation", "socketControlMode"])?.stringValue == mode)
        }

        try await saveMode("automation")
        let service = try ControlService.start(
            registry: registry, settings: settings,
            launch: LaunchIdentity(bundleID: nil, tag: nil, socketPath: socketPath),
            environment: [:], classicMode: nil
        )
        defer { service.stop() }
        #expect(service.server.isRunning)

        try await saveMode("cmuxOnly")
        try service.restartListener()
        #expect(service.server.isRunning)
        #expect(service.server.configuration.accessMode == .cmuxOnly)

        try await saveMode("off")
        try service.restartListener()
        #expect(!service.server.isRunning)
        #expect(!FileManager.default.fileExists(atPath: socketPath))

        try await saveMode("automation")
        try service.restartListener()
        #expect(service.server.isRunning)
        #expect(service.server.configuration.accessMode == .automation)
    }

    /// `SocketControlMode` forced by an administrator (cmux#89361): nothing else picks the mode, and a
    /// profile that changes while cmux runs restarts the listener.
    @MainActor @Test func aForcedModeWinsOverEverythingAndFollowsTheProfile() async throws {
        let socketPath = temporarySocketPath()
        let configURL = URL(fileURLWithPath: socketPath + ".json")
        let profileURL = URL(fileURLWithPath: socketPath + ".plist")
        defer { for url in [configURL, profileURL] { try? FileManager.default.removeItem(at: url) } }
        func force(_ mode: String?) throws {
            let values: [String: Any] = mode.map { ["SocketControlMode": $0] } ?? [:]
            try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: profileURL, options: .atomic)
        }
        try Data(#"{"automation":{"socketControlMode":"automation"}}"#.utf8).write(to: configURL)
        try force("cmuxOnly")
        let registry = ActionRegistry(catalog: [])
        let settings = SettingsController(
            registry: registry, design: DesignSettings(), fileURL: configURL,
            managedReader: PlistManagedPreferenceReader(url: profileURL), managedWatchFiles: []
        )
        defer { settings.stop() }
        await settings.reload()
        let service = try ControlService.start(
            registry: registry, settings: settings,
            launch: LaunchIdentity(bundleID: nil, tag: nil, socketPath: socketPath),
            environment: ["CMUX_NEXT_SOCKET_MODE": "automation"], accessMode: .automation, classicMode: "automation"
        )
        defer { service.stop() }
        #expect(service.server.configuration.accessMode == .cmuxOnly)

        try force("off")
        await settings.reload()
        await until { !service.server.isRunning }
        #expect(!service.server.isRunning)

        try force(nil)
        await settings.reload()
        await until { service.server.isRunning }
        #expect(service.server.isRunning)
        #expect(service.server.configuration.accessMode == .automation)
    }

    /// A Mac that starts with the socket forced off opens it once the profile goes, with no restart of cmux.
    @MainActor @Test func aSocketForcedOffAtLaunchOpensWhenTheProfileLetsIt() async throws {
        let socketPath = temporarySocketPath()
        let configURL = URL(fileURLWithPath: socketPath + ".json")
        let profileURL = URL(fileURLWithPath: socketPath + ".plist")
        defer { for url in [configURL, profileURL] { try? FileManager.default.removeItem(at: url) } }
        // A value with no JSON form still means off.
        for value in ["off", Data([1])] as [Any] {
            func force(_ values: [String: Any]) throws {
                try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: profileURL, options: .atomic)
            }
            try force(["SocketControlMode": value])
            let registry = ActionRegistry(catalog: [])
            let settings = SettingsController(
                registry: registry, design: DesignSettings(), fileURL: configURL,
                managedReader: PlistManagedPreferenceReader(url: profileURL), managedWatchFiles: []
            )
            defer { settings.stop() }
            await settings.reload()
            let service = try ControlService.start(
                registry: registry, settings: settings,
                launch: LaunchIdentity(bundleID: nil, tag: nil, socketPath: socketPath), environment: [:], classicMode: nil
            )
            defer { service.stop() }
            #expect(!service.server.isRunning)
            #expect(!FileManager.default.fileExists(atPath: socketPath))

            try force([:])
            await settings.reload()
            await until { service.server.isRunning }
            #expect(service.server.isRunning)
        }
    }

    @MainActor private func until(_ done: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    /// As in classic, a forced value it does not know, and one wider than cmuxOnly, turn the socket off.
    @Test func aForcedModeThatIsNotCmuxOnlyIsOff() {
        #expect(ControlService.managedAccessMode([:]) == nil)
        #expect(ControlService.managedAccessMode(["SocketControlMode": "cmuxOnly"]) == .cmuxOnly)
        for value in ["off", "automation", "allowAll", "nonsense", true, 1] as [JSONValue] {
            #expect(ControlService.managedAccessMode(["SocketControlMode": value]) == .off, "\(value)")
        }
    }

    @Test func legacyPasswordModeFailsClosed() {
        #expect(ControlService.parseAccessMode("password") == .off)
        #expect(ControlService.resolveAccessMode(
            explicit: nil,
            environment: ["CMUX_NEXT_SOCKET_MODE": "password"],
            configured: nil
        ) == .off)
        #expect(ControlService.resolveAccessMode(
            explicit: nil,
            environment: [:],
            configured: "password"
        ) == .off)
    }

    @Test func legacyCrossUserModesNarrowToSameUserAutomation() {
        for mode in ["allowAll", "openAccess", "fullOpenAccess", "full"] {
            #expect(ControlService.parseAccessMode(mode) == .automation)
        }
    }

    /// The in-place update from classic cmux: a person who chose a stricter socket
    /// mode in classic's Settings keeps it; cmux.json and the environment still win.
    @Test func classicsStoredChoiceOutranksTheNewDefault() throws {
        let name = "cn-classic-socket-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { UserDefaults().removePersistentDomain(forName: name) }
        #expect(ControlService.classicStoredMode(defaults) == nil)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: nil,
                                                 classic: ControlService.classicStoredMode(defaults)) == .automation)

        defaults.set("cmuxOnly", forKey: "socketControlMode")
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: nil,
                                                 classic: ControlService.classicStoredMode(defaults)) == .cmuxOnly)
        defaults.set("off", forKey: "socketControlMode")
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: nil,
                                                 classic: ControlService.classicStoredMode(defaults)) == .off)
        defaults.set("password", forKey: "socketControlMode")
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: nil,
                                                 classic: ControlService.classicStoredMode(defaults)) == .off)
        // cmux.json and the environment still decide first.
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: "automation",
                                                 classic: "off") == .automation)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: ["CMUX_NEXT_SOCKET_MODE": "cmuxOnly"],
                                                 configured: nil, classic: "off") == .cmuxOnly)
        // Classic's older on/off switch.
        defaults.removeObject(forKey: "socketControlMode")
        defaults.set(false, forKey: "socketControlEnabled")
        #expect(ControlService.classicStoredMode(defaults) == "off")
    }

    /// Classic's and older cmux.json's `disabled`/`restricted` keep their
    /// meaning instead of falling through to the broader `.automation`.
    @Test func legacyDisabledAndRestrictedModesMap() {
        #expect(ControlService.parseAccessMode("disabled") == .off)
        #expect(ControlService.parseAccessMode("restricted") == .cmuxOnly)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: "disabled") == .off)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: "restricted") == .cmuxOnly)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: nil,
                                                 classic: "restricted") == .cmuxOnly)
        // A blank environment value is not a mode; it leaves cmux.json to decide.
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: ["CMUX_NEXT_SOCKET_MODE": "  "],
                                                 configured: "off") == .off)
    }

    /// An unrecognized value is reported by `resolveAccessMode` rather than
    /// mapped, and it leaves the documented default in place; an explicit mode
    /// still wins.
    @Test func unrecognizedModeIsReportedNotMapped() {
        #expect(ControlService.parseAccessMode("restircted") == nil)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: "restircted") == .automation)
        #expect(ControlService.resolveAccessMode(explicit: .off, environment: [:], configured: "restircted") == .off)
    }
}
