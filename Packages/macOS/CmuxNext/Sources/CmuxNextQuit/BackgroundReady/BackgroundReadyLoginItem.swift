public import AppKit
import CmuxNextSettings
import os
import ServiceManagement

/// `app.backgroundReady`'s login item (After Quit and at Login): the app itself (`SMAppService.mainApp`),
/// registered while the library says so (``BackgroundReadyRules/registersLoginItem(_:)``), and how a launch
/// tells it was opened as one.
@MainActor
public struct BackgroundReadyLoginItem {
    public init() {}
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.background-ready")

    struct Service {
        var status: @MainActor () -> SMAppService.Status = { SMAppService.mainApp.status }
        var register: @MainActor () throws -> Void = { try SMAppService.mainApp.register() }
        var unregister: @MainActor () throws -> Void = { try SMAppService.mainApp.unregister() }
    }

    /// The Apple event identifies a login launch, but cannot tell which setting registered it.
    /// Only our own stale registration should cause a launch to quit.
    static func launchAction(_ mode: BackgroundReadyRules.Mode, launchedAsLoginItem: Bool,
                             defaults: UserDefaults = .standard) -> BackgroundReadyRules.Launch {
        let action = BackgroundReadyRules.atLaunch(mode, launchedAsLoginItem: launchedAsLoginItem)
        if action == .exitAndUnregister, !defaults.bool(forKey: BackgroundReadySetting.ownsLoginItemKey) {
            return .normal
        }
        return action
    }

    /// Leave an existing Open at Login registration alone, even across a round trip through
    /// After Quit and at Login. The default path needs no main-app service call.
    static func apply(registers: Bool, defaults: UserDefaults = .standard, service: Service = Service()) {
        let key = BackgroundReadySetting.ownsLoginItemKey
        guard registers || defaults.bool(forKey: key) else { return }
        let status = service.status()
        let registered = status == .enabled || status == .requiresApproval
        do {
            if registers {
                guard !registered else { return }
                try service.register()
                defaults.set(true, forKey: key)
            } else {
                if registered { try service.unregister() }
                defaults.removeObject(forKey: key)
                guard registered else { return }
            }
            logger.notice("login item \(registers ? "registered" : "unregistered", privacy: .public)")
        } catch {
            logger.error("login item \(registers ? "register" : "unregister", privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// The launch's open-application Apple event says the system opened cmux as a login item.
    public static func launchedAsLoginItem(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == AEEventID(kAEOpenApplication) else { return false }
        return event.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }
}
