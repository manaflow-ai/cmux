import Foundation
import Testing
@testable import CmuxNextPhone

/// iPhone Use's one-line Bluetooth status: the connected iPhone's name and the single next step in the person's
/// order (plug in and Trust, Bluetooth on, allow cmux to use Bluetooth, Pair), else Ready. No wizard, no window.
@Suite struct IPhoneBluetoothStatusTests {
    static let phone = PhoneDevice(id: PhoneDeviceID(mode: .device, raw: "DEV-1"), name: "Aziz’s iPhone", model: "iPhone17,4",
                                   osVersion: "27.2", state: .ready)
    static let simulator = PhoneDevice(id: PhoneDeviceID(mode: .simulator, raw: "SIM-1"), name: "iPhone 17", model: "iPhone",
                                       osVersion: "27.0", state: .ready)

    static func status(_ readiness: IPhoneDriverReadiness?, trusted: Bool? = true, mac: Bool? = true,
                       developerMode: Bool? = true, phone: PhoneDevice? = phone) -> IPhoneBluetoothStatus {
        IPhoneBluetoothStatus.make(.init(phone: phone, trusted: trusted, readiness: readiness, macBluetoothOn: mac,
                                         developerMode: developerMode, macName: "Aziz’s MacBook Pro"))
    }

    @Test func noRealPhoneAsksForOne() {
        for device in [nil, Self.simulator] as [PhoneDevice?] {
            let status = Self.status(nil, phone: device)
            #expect(status.next == .connectPhone && status.phoneName == nil)
        }
    }

    @Test func beforeTheFirstReadItIsChecking() {
        #expect(Self.status(nil, trusted: nil).next == .checking)
    }

    @Test func aPhoneThatHasNotTrustedThisMacShowsByNameWhateverBluetoothSays() {
        // The Bluetooth helper is off too: the phone's name still shows, and the step is Trust.
        let status = Self.status(.unavailable(BluetoothStrings.helperOff), trusted: false)
        #expect(status.phoneName == "Aziz’s iPhone")
        #expect(status.next == .trust)
        #expect(Self.status(.needsSetup(BluetoothStrings.connectCable)).next == .trust)
    }

    @Test(arguments: [
        (IPhoneDriverReadiness.needsSetup(BluetoothStrings.permission), IPhoneBluetoothStatus.Next.allowBluetooth),
        (.unavailable(BluetoothStrings.helperOff), .allowBluetooth),
        (.needsSetup(BluetoothStrings.pair), .pair),
    ])
    func eachBluetoothStepIsOneLine(_ readiness: IPhoneDriverReadiness, _ next: IPhoneBluetoothStatus.Next) {
        let status = Self.status(readiness)
        #expect(status.next == next)
        #expect(status.offersAllowBluetooth == (next == .allowBluetooth))
    }

    @Test func theMacsBluetoothOffComesBeforeThePermission() {
        #expect(Self.status(.needsSetup(BluetoothStrings.permission), mac: false).next == .macBluetoothOff)
        // The helper's own "Bluetooth is off" is the step even when the Mac's power can't be read (macOS 27 has no
        // ControllerPowerState), before the permission.
        #expect(Self.status(.unavailable(BluetoothStrings.macBluetoothOff), mac: nil).next == .macBluetoothOff)
        #expect(BluetoothIPhoneDriver.readiness(for: BluetoothHostError(code: "bluetooth_off", message: "off"))
            == .unavailable(BluetoothStrings.macBluetoothOff))
        #expect(BluetoothHostError.parse("bluetooth_off: this Mac's Bluetooth is off").code == "bluetooth_off")
        // Regression, 2026-12-12: Bluetooth on, its power unreadable, the helper unable to start: never "Turn on
        // Bluetooth"; the helper's own sentence.
        #expect(Self.status(.unavailable(BluetoothStrings.unavailable), mac: nil).next == .unavailable(BluetoothStrings.unavailable))
        #expect(Self.status(.unavailable(BluetoothStrings.unavailable), mac: true).next == .unavailable(BluetoothStrings.unavailable))
    }

    @Test func readyIsReady() {
        let status = Self.status(.ready)
        #expect(status.isReady && status.next == nil)
        #expect(status.line == IPhoneBluetoothStatusStrings.ready)
        // Ready says what to ask an agent; AssistiveTouch is the checklist's last step, a check for the person.
        #expect(status.line.contains("agent"))
        #expect(status.steps.last?.step == .assistiveTouch && status.steps.last?.state == .unknown)
    }

    @Test func bluetoothReadyWithDeveloperModeOffAsksForDeveloperMode() {
        // Taps work without it, but screenshots and app launches over the cable don't: the last step is Developer Mode.
        let status = Self.status(.ready, developerMode: false)
        #expect(status.next == .developerMode && !status.isReady)
        #expect(status.line.contains("Developer Mode"))
        // Unknown (an older phone that doesn't say) is not a step.
        #expect(Self.status(.ready, developerMode: nil).isReady)
        // Earlier steps come first.
        #expect(Self.status(.needsSetup(BluetoothStrings.pair), developerMode: false).next == .pair)
    }

    @Test func theStatusIsAboutTheIPhoneOnTheCable() {
        // devicectl lists a paired phone that is far away as ready too: the wired one is the one to show.
        func phone(_ raw: String, _ name: String, transport: String?) -> PhoneDevice {
            PhoneDevice(id: PhoneDeviceID(mode: .device, raw: raw), name: name, model: "iPhone", osVersion: "27.2",
                        state: .ready, transport: transport)
        }
        let away = phone("AWAY", "Aziz", transport: nil)
        let wired = phone("WIRED", "iPhone", transport: "usb")
        #expect(PhoneService.statusPhone([Self.simulator, away, wired])?.id == wired.id)
        #expect(PhoneService.statusPhone([Self.simulator, away])?.id == away.id)
        #expect(PhoneService.statusPhone([Self.simulator]) == nil)
    }

    @Test func thePairLineNamesThisMac() {
        #expect(Self.status(.needsSetup(BluetoothStrings.pair)).line.contains("Aziz’s MacBook Pro"))
    }

    @Test func thePersonsCopyNamesNoInternalParts() {
        let lines: [IPhoneBluetoothStatus.Next?] = [nil, .connectPhone, .trust, .macBluetoothOff, .allowBluetooth, .pair, .developerMode, .checking]
        let copy = lines.map { IPhoneBluetoothStatusStrings.line($0, macName: "Mac") }
            + [BluetoothStrings.permission, BluetoothStrings.helperOff, BluetoothStrings.pair, BluetoothStrings.connectCable]
        for line in copy {
            #expect(!line.contains("Computer Use") && !line.contains("cmux Remote"), Comment(rawValue: line))
        }
    }

    @Test func agentsAreToldWhereThePersonSeesTheStep() {
        #expect(IPhoneBluetoothStatus.agentPointer.contains("Settings > iPhone Use"))
        let error = PhoneError.driverNotReady(kind: .bluetooth, why: .needsSetup(BluetoothStrings.pair))
        #expect(error.description.contains(BluetoothStrings.pair))
        #expect(error.description.contains("Settings > iPhone Use"))
        #expect(!error.description.contains("Computer Use"))
    }

    @Test func theMacsBluetoothIsReadFromItsPreferences() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ plist: [String: Any]) throws -> URL {
            let url = dir.appending(path: "\(UUID().uuidString).plist")
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: url)
            return url
        }
        #expect(IPhoneBluetoothStatus.readMacBluetoothOn(file: try write(["ControllerPowerState": 1])) == true)
        #expect(IPhoneBluetoothStatus.readMacBluetoothOn(file: try write(["ControllerPowerState": 0])) == false)
        #expect(IPhoneBluetoothStatus.readMacBluetoothOn(file: try write([:])) == nil)
        #expect(IPhoneBluetoothStatus.readMacBluetoothOn(file: dir.appending(path: "missing.plist")) == nil)
    }

}
