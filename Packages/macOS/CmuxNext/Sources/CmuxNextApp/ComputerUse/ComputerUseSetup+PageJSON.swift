import CmuxNextMacScreen
import CmuxNextOnboarding
import CmuxNextSettings
import Foundation

extension ComputerUseSetup {
    /// The Settings page's Computer Use card (`cmux.settings.host.lists`
    /// `computer_use`) and `computer_use.status`: live through
    /// `cmux.settings.host.changed`, since the host lists read this
    /// observable model. Grants are null while unknown; `helper` names the
    /// app that holds them.
    var pageJSON: CmuxNextSettings.JSONValue {
        let known = phase == .ready
        var fields: [String: CmuxNextSettings.JSONValue] = [
            "phase": .string(phase.rawValue),
            "accessibility": known ? .bool(permissions.accessibility) : .null,
            "screen_recording": known ? .bool(permissions.screenRecording) : .null,
            "bluetooth": known ? permissions.bluetooth.map(CmuxNextSettings.JSONValue.bool) ?? .null : .null,
            "helper": helperAppURL.map { .string($0.deletingPathExtension().lastPathComponent) } ?? .null,
        ]
        remote?.addSettingsFields(to: &fields)
        return .object(fields)
    }
}
