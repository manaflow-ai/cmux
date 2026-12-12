import CmuxNextOnboarding
import CmuxNextAgentPermissions
@testable import CmuxNextApp
import Foundation
import Testing

@MainActor struct ComputerUsePermissionRequestTests {
    /// Continue on the agent card shows the Computer Use window; the grant is requested only when the
    /// person clicks Allow there (`ComputerUseSetup.open`), for that grant alone.
    @Test(arguments: [PermissionKind.accessibility, .screenRecording, .computerUse])
    func agentContinueShowsTheWindowAndAllowRequestsOnlyThatGrant(_ kind: PermissionKind) {
        var requested: [ComputerUsePermissionPane] = []
        var opened: [URL] = []
        var enabled = 0
        var shown = 0
        let setup = ComputerUseSetup(
            inputs: { .init(disabledByPolicy: false, enabled: false, helper: .off) },
            openURL: { opened.append($0) },
            requestPermission: { requested.append($0) },
            enableSetting: { enabled += 1 }
        )
        let opener = SystemPermissionOpener(setup: setup, showComputerUse: { shown += 1 }, openURL: { opened.append($0) })
        opener.open(kind, target: nil)
        #expect(enabled == 1)
        #expect(shown == 1)
        #expect(requested.isEmpty)
        #expect(opened.isEmpty)

        let pane: ComputerUsePermissionPane = kind == .screenRecording ? .screenRecording : .accessibility
        setup.open(pane)
        #expect(requested == [pane])
        #expect(opened == [ComputerUseSetup.settingsURL(pane)].compactMap { $0 })
    }

    /// The card hides after Continue because the Computer Use window takes over cmux Remote's grants.
    @Test func theCardStepsAsideForComputerUseKinds() {
        for kind in [PermissionKind.accessibility, .screenRecording, .computerUse] {
            #expect(SystemPermissionOpener.guidesInWindow(kind))
        }
        #expect(!SystemPermissionOpener.guidesInWindow(.fullDiskAccess))
    }

    @Test func launchAndStatusNeverRequestGrantsButSetupRequestsOnlyTheClickedGrant() {
        var requested: [ComputerUsePermissionPane] = []
        var opened: [URL] = []
        let setup = ComputerUseSetup(
            inputs: { .init(disabledByPolicy: false, enabled: true, helper: .off) },
            openURL: { opened.append($0) },
            requestPermission: { requested.append($0) }
        )
        setup.start()
        setup.recheck()
        _ = setup.pageJSON
        #expect(requested.isEmpty)
        #expect(opened.isEmpty)

        setup.open(.accessibility)
        #expect(requested == [.accessibility])
        #expect(opened.last?.absoluteString.hasSuffix("Privacy_Accessibility") == true)

        setup.open(.screenRecording)
        #expect(requested == [.accessibility, .screenRecording])
        #expect(opened.last?.absoluteString.hasSuffix("Privacy_ScreenCapture") == true)
    }
}

/// Bluetooth (iPhone Use's bluetooth driver) is the Computer Use helper's grant: Continue asks the
/// helper for it through cmux Remote (no Computer Use window: its step guides only Accessibility and
/// Screen Recording) and opens its Privacy & Security list; its status is the helper's report, unknown
/// until a helper that probes Bluetooth answers.
@MainActor struct BluetoothPermissionRequestTests {
    @Test func continueAsksTheHelperAndOpensTheBluetoothList() {
        var opened: [URL] = []
        var granted: [String] = []
        var shown = 0
        let setup = ComputerUseSetup(
            inputs: { .init(disabledByPolicy: false, enabled: true, helper: .off) },
            openURL: { opened.append($0) },
            requestPermission: { _ in }
        )
        let opener = SystemPermissionOpener(setup: setup, showComputerUse: { shown += 1 }, openURL: { opened.append($0) },
                                            requestHelperGrant: { granted.append($0) })
        #expect(!SystemPermissionOpener.guidesInWindow(.bluetooth))
        opener.open(.bluetooth, target: nil)
        #expect(granted == ["bluetooth"])
        #expect(shown == 0)
        #expect(opened.map(\.absoluteString) == ["x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth"])
    }

    @Test func theHelpersStatusCarriesBluetoothWhenItReportsIt() {
        guard case .answered(let with, _)? = ComputerUseSetup.grants(fromStatus: [
            "permissions": ["accessibility": true, "screen_recording": true, "bluetooth": false],
        ]) else { Issue.record("a status with grants is an answer"); return }
        #expect(with.bluetooth == false)
        guard case .answered(let without, _)? = ComputerUseSetup.grants(fromStatus: [
            "permissions": ["accessibility": true, "screen_recording": false],
        ]) else { Issue.record("a status with grants is an answer"); return }
        #expect(without.bluetooth == nil)
        #expect(without.accessibility && !without.screenRecording)
    }
}
