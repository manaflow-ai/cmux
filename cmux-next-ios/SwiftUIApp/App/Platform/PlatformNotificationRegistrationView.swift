import SwiftUI
import ActivityKit
import UserNotifications

/// Mount beside notification preferences to report iOS authorization status.
struct PlatformNotificationRegistrationView: View {
    let settings: FeatureSettings
    private let notifications = PlatformNotificationService.shared
    @SwiftUI.Environment(\.scenePhase) private var scenePhase
    @State private var liveActivitiesAllowed = ActivityAuthorizationInfo().areActivitiesEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if notifications.permissionStatus == .denied {
                Text("Notifications are blocked in iOS Settings.")
                systemSettingsButton
            }
            if settings.liveActivitiesEnabled, !liveActivitiesAllowed {
                Text("Live Activities are blocked in iOS Settings.")
                systemSettingsButton
            }
        }
        .font(T3Typography.supporting)
        .task { await notifications.refreshPermissionStatus() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                liveActivitiesAllowed = ActivityAuthorizationInfo().areActivitiesEnabled
                Task { await notifications.refreshPermissionStatus() }
            }
        }
    }

    private var systemSettingsButton: some View {
        Button("Open iOS Settings") {
            guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(url)
        }
    }
}
