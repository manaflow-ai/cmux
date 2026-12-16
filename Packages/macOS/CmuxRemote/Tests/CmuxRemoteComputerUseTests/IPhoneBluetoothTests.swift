// SPDX-License-Identifier: GPL-3.0-or-later
@testable import CmuxRemoteComputerUse
import Foundation
import Testing

/// iPhone Use's bluetooth requests as the worker reads them (IPhoneBluetooth.swift), and the HID control
/// channel's answers (ClassicHIDDevice.swift). The report bytes and plans are tested in cmux-phone-core.
@Suite struct IPhoneBluetoothTests {
    @Test func aBluetoothLineCarriesItsRequest() throws {
        let line: [String: Any] = ["type": "iphone-bluetooth", "id": 7, "request": ["op": "connect", "address": "AA:BB:CC:DD:EE:FF"]]
        guard case .iphoneBluetooth(let id, let data) = try #require(WorkerControl(line: line)) else {
            Issue.record("not an iphone-bluetooth line")
            return
        }
        #expect(id == 7)
        let request = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(request["op"] as? String == "connect")
        #expect(WorkerControl(line: ["type": "iphone-bluetooth", "id": 8]) == .unknown(id: 8, type: "iphone-bluetooth"))
        // The mirroring line still reads as mirroring.
        guard case .iphoneMirroring = try #require(WorkerControl(line: ["type": "iphone-mirroring", "id": 1, "request": ["op": "window"]])) else {
            Issue.record("a mirroring line read as another kind")
            return
        }
    }

    @Test func writeStepsAreAllOrNothing() {
        guard case .success(let steps) = IPhoneBluetooth.steps([["report": "a10201000000", "after_ms": 50], ["report": "A102"]]) else {
            Issue.record("good steps were refused")
            return
        }
        #expect(steps == [.init(report: [0xA1, 0x02, 0x01, 0, 0, 0], afterMS: 50), .init(report: [0xA1, 0x02], afterMS: 0)])
        // A bad report, an odd hex, an empty or oversized report, or an unbounded wait refuses the whole write.
        for bad: [String: Any] in [["report": "zz"], ["report": "a10"], ["report": ""], ["report": String(repeating: "00", count: 17)],
                                   ["report": "a1", "after_ms": 60_000], ["report": "a1", "after_ms": -1], ["after_ms": 5]] {
            guard case .failure(let failure) = IPhoneBluetooth.steps([["report": "a1"], bad]) else {
                Issue.record("accepted \(bad)")
                continue
            }
            #expect(failure.code == "bad_request")
        }
        let tooLong = [[String: Any]](repeating: ["report": "a1", "after_ms": 8_000], count: 2)
        guard case .failure = IPhoneBluetooth.steps(tooLong) else {
            Issue.record("a write longer than a host call was accepted")
            return
        }
        let tooMany = [[String: Any]](repeating: ["report": "a1"], count: IPhoneBluetooth.maxSteps + 1)
        guard case .failure = IPhoneBluetooth.steps(tooMany) else {
            Issue.record("an unbounded write was accepted")
            return
        }
    }

    @Test func badRequestsAreRefusedBeforeTouchingBluetooth() async {
        let bluetooth = IPhoneBluetooth()
        let requests: [[String: Any]] = [
            [:], ["op": "pair"], ["op": "start"], ["op": "start", "record": "xyz"],
            ["op": "connect", "address": "not an address"], ["op": "connect", "address": "AA:BB:CC:DD:EE"],
            ["op": "write"], ["op": "write", "steps": [["report": "q"]]],
            ["op": "write", "address": "not an address", "steps": [["report": "a1"]]],
            ["op": "capture", "udid": "U", "device_name": "iPhone", "path": "relative.png"],
            ["op": "capture", "udid": "", "device_name": "iPhone", "path": "/tmp/x.png"],
        ]
        for request in requests {
            guard case .failure(let failure) = await bluetooth.handle(request) else {
                Issue.record("accepted \(request)")
                continue
            }
            #expect(failure.code == "bad_request", "\(request)")
        }
    }

    /// Two phones linked to this Mac (2026-12-15): a write goes to the phone it names, one phone's link never stands in
    /// for another's, and a write naming no phone is refused when two are linked rather than sent to either.
    @Test func eachPhoneHasItsOwnLink() {
        let one = ["14:35:B7:C4:C6:C0": "16 Plus"]
        let two = ["14:35:B7:C4:C6:C0": "16 Plus", "5C:B8:B7:6D:05:ED": "Duo"]
        #expect(ClassicHIDDevice.pick(two, for: "5C:B8:B7:6D:05:ED") == "Duo")
        #expect(ClassicHIDDevice.pick(two, for: "14:35:b7:c4:c6:c0") == "16 Plus", "lockdown and CoreBluetooth spell it differently")
        #expect(ClassicHIDDevice.pick(one, for: "5C:B8:B7:6D:05:ED") == nil, "the other phone's link is not this one's")
        #expect(ClassicHIDDevice.pick(one, for: nil) == "16 Plus")
        #expect(ClassicHIDDevice.pick(two, for: nil) == nil)
        #expect(ClassicHIDDevice.pick([String: String](), for: nil) == nil)
    }

    /// The helper listens for paired iPhones only: never a paired keyboard, mouse or headphones (2026-12-15).
    @Test func onlyPhonesAreListenedFor() {
        #expect(ClassicHIDDevice.mayBePhone(model: "iPhone17,4"))
        #expect(ClassicHIDDevice.mayBePhone(model: "iPhone19,4"))
        #expect(ClassicHIDDevice.mayBePhone(model: nil), "a peer whose model isn't known may be the phone")
        #expect(!ClassicHIDDevice.mayBePhone(model: "AirPods3,4"))
        #expect(!ClassicHIDDevice.mayBePhone(model: "MagicKeyboard1,1"))
    }

    @Test func addressesAreSixHexPairs() {
        #expect(IPhoneBluetooth.isAddress("AA:BB:CC:DD:EE:FF"))
        #expect(IPhoneBluetooth.isAddress("0a:1b:2c:3d:4e:5f"))
        #expect(!IPhoneBluetooth.isAddress("AA:BB:CC:DD:EE:GG"))
        #expect(!IPhoneBluetooth.isAddress("AABBCCDDEEFF"))
        #expect(!IPhoneBluetooth.isAddress("AA:BB:CC:DD:EE:FF:00"))
    }

    @Test func refusalsCarryTheCodesTheAppMaps() {
        #expect(IPhoneBluetooth.Failure.permission("Bluetooth").code == "permission")
        #expect(IPhoneBluetooth.Failure.unavailable.code == "bluetooth_unavailable")
        #expect(IPhoneBluetooth.Failure.notConnected.code == "bluetooth_not_connected")
        #expect(IPhoneBluetooth.Failure.noFrame.code == "capture_no_frame")
    }

    @Test func controlChannelAnswersHandshakesAndReports() {
        // SET_PROTOCOL (0x70), SET_IDLE (0x90), SET_REPORT (0x50): a successful handshake.
        #expect(HIDPControl.reply(header: 0x70, reportID: nil) == [0x00])
        #expect(HIDPControl.reply(header: 0x90, reportID: 0) == [0x00])
        #expect(HIDPControl.reply(header: 0x52, reportID: 1) == [0x00])
        // HID_CONTROL (suspend, exit suspend, unplug): no answer.
        #expect(HIDPControl.reply(header: 0x13, reportID: nil).isEmpty)
        // GET_REPORT for the pointer: its id and an empty 8-byte body.
        #expect(HIDPControl.reply(header: 0x41, reportID: 2) == [0xA1, 2, 0, 0, 0, 0, 0, 0, 0, 0])
        #expect(HIDPControl.reply(header: 0x41, reportID: 3) == [0xA1, 3, 0, 0])
    }
}
