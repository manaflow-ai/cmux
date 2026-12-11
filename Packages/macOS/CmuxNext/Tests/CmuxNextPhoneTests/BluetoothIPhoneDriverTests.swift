import Foundation
import Testing
@testable import CmuxNextPhone

/// The bluetooth real-iPhone driver's Swift glue (plans/cmux-next/iphone-use.md): the HIDP control channel answers,
/// the hex the Rust plans come in, and a failed `devicectl` display read. The report bytes, the plans and the
/// display parsing are tested in `cmux-phone-core` (bluetooth_hid_tests.rs).
@Suite struct BluetoothIPhoneDriverTests {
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

    @Test func hexReadsEitherCaseAndSkipsJunk() {
        #expect([UInt8](Data(hex: "a1020aFF")) == [0xA1, 0x02, 0x0A, 0xFF])
        #expect([UInt8](Data(hex: "a1 02\n0")) == [0xA1, 0x02])
        #expect(Data(hex: "").isEmpty)
    }

    @Test func aFailedDisplayReadIsACommandFailure() async {
        let runner = FakePhoneRunner()
        runner.answer(["devicectl", "device", "info", "displays"], PhoneCommandResult(status: 1, stderr: "locked"))
        let driver = BluetoothIPhoneDriver(runner: runner)
        await #expect(throws: PhoneError.self) { try await driver.screenPoints("UDID") }
    }
}
