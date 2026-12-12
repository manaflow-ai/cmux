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

    /// An unrecognized value is reported, not mapped, and fails closed to
    /// `cmuxOnly` when no later source names a recognized mode; an explicit
    /// mode still wins.
    @Test func unrecognizedModeFailsClosed() {
        #expect(ControlService.parseAccessMode("restircted") == nil)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: "restircted") == .cmuxOnly)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: ["CMUX_NEXT_SOCKET_MODE": "allowEverything"],
                                                 configured: nil) == .cmuxOnly)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: nil, classic: "bogus") == .cmuxOnly)
        #expect(ControlService.resolveAccessMode(explicit: .off, environment: [:], configured: "restircted") == .off)
        // A recognized value after the ignored one still decides.
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: ["CMUX_NEXT_SOCKET_MODE": "restircted"],
                                                 configured: "off") == .off)
        #expect(ControlService.resolveAccessMode(explicit: nil, environment: [:], configured: "restircted",
                                                 classic: "automation") == .automation)
    }

    /// Nothing set (or only blank values) keeps the documented default and warns about nothing.
    @Test func nothingSetKeepsTheDefault() {
        let unset = ControlService.resolveAccessModeReport(explicit: nil, environment: [:], configured: nil)
        #expect(unset.mode == ControlService.defaultAccessMode)
        #expect(unset.mode == .automation)
        #expect(unset.warning == nil)
        let blank = ControlService.resolveAccessModeReport(explicit: nil, environment: ["CMUX_NEXT_SOCKET_MODE": " "],
                                                           configured: "", classic: nil)
        #expect(blank.mode == .automation)
        #expect(blank.warning == nil)
    }

    /// The one-line warning names the ignored value and the mode in effect; a recognized value warns about nothing.
    @Test func ignoredValueWarningNamesValueAndMode() throws {
        let report = ControlService.resolveAccessModeReport(explicit: nil, environment: [:], configured: "restircted")
        let warning = try #require(report.warning)
        #expect(warning.contains("restircted"))
        #expect(warning.contains("cmuxOnly"))
        #expect(!warning.contains("\n"))
        let fallThrough = ControlService.resolveAccessModeReport(explicit: nil, environment: ["CMUX_NEXT_SOCKET_MODE": "nope"],
                                                                 configured: "off")
        #expect(fallThrough.mode == .off)
        #expect(try #require(fallThrough.warning).contains("off"))
        #expect(ControlService.resolveAccessModeReport(explicit: nil, environment: [:], configured: "restricted").warning == nil)
        #expect(ControlService.resolveAccessModeReport(explicit: .automation, environment: [:], configured: "nope").warning == nil)
    }
}
