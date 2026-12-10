import AppKit
import Foundation
import Testing
@testable import CmuxNextPhone

/// The phone tab's chrome (2026-12-09 review): the dock's divider only between two groups, and the
/// device picker's text clear of its pill's edges.
@MainActor
@Suite struct PhoneTabDockTests {
    func tab(showing device: PhoneDeviceID) async throws -> PhoneTabView {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("devicectl-list")))
        let service = PhoneService(backend: XcodePhoneBackend(runner: runner), recordings: temporaryFolder(), scratch: temporaryFolder())
        try await service.reload()
        let tab = PhoneTabView(service: service, device: device)
        tab.frame = NSRect(x: 0, y: 0, width: 700, height: 900)
        tab.syncControls()
        tab.layoutSubtreeIfNeeded()
        return tab
    }

    /// A real iPhone has no Home, App Switcher or Lock here, so a divider before Screenshot separated nothing.
    @Test func aPhoneWithoutHardwareButtonsHasNoDivider() async throws {
        let tab = try await tab(showing: PhoneDeviceID(mode: .device, raw: "00008140-0000000000000001"))
        defer { tab.close() }
        #expect(tab.homeButton.isHidden && tab.lockButton.isHidden && tab.switcherButton.isHidden)
        #expect(tab.dockDivider.isHidden)
    }

    @Test func thePickerTextHasRoomInsideItsPill() async throws {
        let tab = try await tab(showing: PhoneDeviceID(mode: .device, raw: "00008140-0000000000000001"))
        defer { tab.close() }
        let box = try #require(tab.picker.superview)
        #expect(tab.picker.frame.minX >= 14)
        #expect(box.bounds.maxX - tab.picker.frame.maxX >= 14)
    }
}
