@testable import CmuxNextControl
import Foundation
import Testing

@Suite struct ControlServiceAccessModeTests {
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
