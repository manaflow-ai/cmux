public import CmuxNextPageContract

/// Bridges ``SettingsController`` to ``MobileHostSettingsAccess`` without extending the controller type.
@MainActor
public final class SettingsMobileHostAccess: MobileHostSettingsAccess {
    private let controller: SettingsController

    public nonisolated init(_ controller: SettingsController) {
        self.controller = controller
    }

    public var allowIPhoneConnections: Bool { controller.snapshot.mobile.allowIPhoneConnections }
    public var startFromPhone: Bool { controller.snapshot.mobile.startFromPhone }
    public var autoApprovePhones: Bool { controller.snapshot.mobile.autoApprovePhones }
    public var siteDataHandoff: Bool { controller.snapshot.mobile.siteDataHandoff }
    public var phoneFolderAccess: Bool {
        controller.snapshot.mobile.phoneFolderAccess && controller.managedPolicy["DisableFileTransfer"] != .bool(true)
    }
    public var chatFileRoots: [String] {
        let chats = controller.chatSettings
        return chats.roots + chats.managedRoots
    }

    public func setAllowIPhoneConnections(_ enabled: Bool) async throws {
        try await controller.setSetting(at: MobileSettings.allowIPhoneConnectionsPath, to: .bool(enabled), by: .user)
    }
}
