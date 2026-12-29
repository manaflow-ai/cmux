import AppKit
@testable import CmuxNextPhone
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct PhoneTabViewControlsCacheTests {
    private func makeService() throws -> PhoneService {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("devicectl-list")))
        let backend = XcodePhoneBackend(runner: runner)
        return PhoneService(
            backend: backend,
            recorder: PhoneRecorder(backend: backend, root: temporaryFolder(), makeID: { "rec" }),
            scratch: temporaryFolder()
        )
    }

    @Test func syncControlsCachesPickerMenuAndGuardsRedundantControlWrites() async throws {
        let service = try makeService()
        let devices = try await service.reload()
        #expect(!devices.isEmpty)

        let tab = PhoneTabView(service: service, device: devices[0].id)
        defer { tab.close() }

        tab.syncControls()
        let buildsAfterFirst = tab.pickerRebuildCount
        let writesAfterFirst = tab.controlWriteCount
        #expect(buildsAfterFirst >= 1)

        // Repeat syncControls with unchanged devices and selection performs zero rebuilds and zero control writes.
        tab.syncControls()
        #expect(tab.pickerRebuildCount == buildsAfterFirst)
        #expect(tab.controlWriteCount == writesAfterFirst)

        // External picker menu clearance is detected and repaired cleanly.
        tab.picker.removeAllItems()
        tab.syncControls()
        #expect(tab.pickerRebuildCount == buildsAfterFirst + 1)
        #expect(tab.picker.numberOfItems == devices.count)

        // Selecting another device updates selection without rebuilding the menu.
        if devices.count > 1 {
            tab.select(devices[1].id)
            #expect(tab.pickerRebuildCount == buildsAfterFirst + 1)
            #expect(tab.picker.indexOfSelectedItem == 1)
        }
    }
}
