import SwiftUI

@main
@MainActor
struct CmuxMobileApp: App {
    @UIApplicationDelegateAdaptor(T3PlatformAppDelegate.self) private var appDelegate
    @State private var model: FeatureRootModel

    init() {
        NativeDiagnostics.shared.start()
        let client = NativeFeatureClient()
        let model = FeatureRootModel(client: client)
        _model = State(initialValue: model)
        PlatformBackgroundRefreshCoordinator.shared.install { [weak model] in
            guard let model else { return false }
            return await model.refreshInBackground()
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView {
                PlatformRootView(model: model)
            }
        }
    }
}
