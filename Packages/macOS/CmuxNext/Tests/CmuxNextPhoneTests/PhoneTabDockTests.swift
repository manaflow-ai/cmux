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
        // The alignment rect, what Auto Layout pins: a pop-up's frame reaches 5 pt past it for its bezel,
        // which a borderless one does not draw (frame.minX was 9 with the text 14 pt in).
        let text = tab.picker.alignmentRect(forFrame: tab.picker.frame)
        #expect(text.minX >= 14)
        #expect(box.bounds.maxX - text.maxX >= 14)
        // The pill is a capsule around the text, so its corner follows its height (the concentric-containers guard).
        let shell = try #require(box.superview)
        #expect(abs(shell.frame.height - 28) < 0.5)
        #expect(abs(tab.picker.frame.midY - box.bounds.midY) < 1)
    }

    /// A 195 pt pane while recording drew Send over the red stop button: what does not fit leaves whole,
    /// Stop stays (a recording can always be ended), and the divider never ends the row.
    @Test func aNarrowDockDropsWholeControlsAndKeepsStop() {
        let all = Set(PhoneDockFit.Control.allCases)
        for width in stride(from: CGFloat(40), through: 600, by: 5) {
            let fit = PhoneDockFit.fit(all, width: width, recording: true)
            #expect(PhoneDockFit.measure(fit.shown) <= max(width, PhoneDockFit.measure([])))
            if fit.divider { #expect(fit.shown.last.map { !$0.isHardware } == true && fit.shown.first?.isHardware == true) }
        }
        // Stop stays at every width that holds one button (review: under ~177 pt it dropped for the hardware buttons).
        for width in stride(from: PhoneDockFit.measure([.record]), through: 600, by: 1) {
            #expect(PhoneDockFit.fit(all, width: width, recording: true).shown.contains(.record), "width \(width)")
        }
        let narrow = PhoneDockFit.fit(all, width: 195 - PhoneDockFit.margin, recording: true)
        #expect(narrow.shown.contains(.record) && !narrow.shown.contains(.send) && !narrow.shown.contains(.notes))
        // Without hardware buttons there is never a divider.
        #expect(!PhoneDockFit.fit([.screenshot, .record], width: 600, recording: false).divider)
        #expect(PhoneDockFit.fit(all, width: 600, recording: true).shown == PhoneDockFit.Control.allCases)
    }

    /// Switching from a shut down phone to a booted one kept "This phone is shut down" under the live screen.
    @Test func aHintLeavesWhenItStopsBeingTrue() async throws {
        let tab = try await tab(showing: PhoneDeviceID(mode: .device, raw: "00008140-0000000000000001"))
        defer { tab.close() }
        tab.status.stringValue = PhoneStrings.shutDownHint
        tab.syncControls()
        #expect(tab.status.stringValue != PhoneStrings.shutDownHint)
        // A result (a saved file) stays until something replaces it.
        tab.status.stringValue = PhoneStrings.saved("/tmp/shot.png")
        tab.syncControls()
        #expect(tab.status.stringValue == PhoneStrings.saved("/tmp/shot.png"))
    }

    /// Booting from the tab: the Boot button and a click on the outline stay off until the boot ends, and the
    /// status says "Booting…", never "shut down", meanwhile (review: a second click showed simctl's error).
    @Test func aBootingPhoneSaysSoAndCannotBeBootedTwice() async throws {
        let shutDown = PhoneDeviceID(mode: .simulator, raw: "65012AB1-DD13-4B23-981E-A5EA94DE2A0E")
        let tab = try await tab(showing: shutDown)
        defer { tab.close() }
        #expect(!tab.bootButton.isHidden && tab.bootButton.isEnabled)
        tab.bootingID = shutDown
        tab.syncControls()
        #expect(!tab.bootButton.isEnabled)
        #expect(tab.status.stringValue == PhoneStrings.booting)
    }
}
