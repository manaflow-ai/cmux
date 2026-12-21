import CmuxNextActions
import CmuxNextSettings

/// Help > Feature Flags (`help.featureFlags`): opens Settings > Labs and, for verified staff, Staff Flags.
struct FeatureFlagsPage {
    static let settingKey = CmuxConfigSnapshot.previewFeaturesPath.joined(separator: ".")
    let services: AppServices
    @MainActor func open(_ invocation: ActionInvocation) throws {
        try services.settingsWindow.show(section: nil, setting: Self.settingKey, focus: invocation.allowsViewChange)
        services.cloud.staffFlagsPresenter.refreshAndPresent(service: services.cloud.staffFlags)
    }
}
