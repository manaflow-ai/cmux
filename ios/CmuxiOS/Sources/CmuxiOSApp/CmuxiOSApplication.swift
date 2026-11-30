public import CmuxChiefVoiceCore
import CmuxHomeCore
#if canImport(CmuxMobileFFI)
import CmuxMobileFFI
#endif
public import UIKit

/// Entry points the app target's thin `@main` delegate calls.
@MainActor
public enum CmuxiOSApplication {
    /// Builds the root view controller for a new window scene.
    public static func makeRootViewController() -> UIViewController {
        RootViewController(container: container)
    }

    /// Call from `application(_:didFinishLaunchingWithOptions:)` so the
    /// notification delegate exists before a cold-start banner tap arrives.
    public static func prepare() {
        installHomeRules()
        _ = container
    }

    /// CmuxHomeCore's chat rules (thought headlines, the Chiefs that answer) ask cmux-mobile-ffi's
    /// `homeJson`, the Rust the Mac asks through `cmux_home_call`. Before the first mobile-ffi pin the
    /// app links no CmuxMobileFFI and the rules answer nothing (no thought narration).
    private static func installHomeRules() {
        #if canImport(CmuxMobileFFI)
        HomeChatRules.install { op, json in try homeJson(operation: op, request: json) }
        #endif
    }

    public static func didRegisterForRemoteNotifications(deviceToken: Data) {
        Task { await container.push.didRegister(token: deviceToken) }
    }

    /// An App Intent (Action Button, Siri, Shortcuts, Control Center) asked
    /// for a Chief call or voice note; it waits until Home is ready.
    public static func handle(_ request: ChiefVoiceRequest) {
        container.chiefCall.handle(request)
    }

    private static let container = AppContainer()
}
