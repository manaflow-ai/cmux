import CmuxNextActions
@testable import CmuxNextControl
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextTestSupport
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
        let defaults = try #require(UserDefaults(testSuiteName: name))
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
