import CmuxNextCompat
public import CmuxNextWakeups
public import Foundation
public import ServiceManagement

/// The login item behind starting cmux from a phone (`mobile.startFromPhone`, cmux-next-ios PROTOCOL.md
/// "Starting cmux from a phone"): `Contents/Library/LaunchAgents/com.cmux.mobile-standby.plist`
/// (written by scripts/cmux-next/bundle-server-helper.sh, label `<bundle id>.mobile-standby`) runs the
/// bundled `cmux-mobile-host standby --bundle-id <bundle id>` at login and after a failure. The helper
/// holds only the standby key; it keeps this Mac listed for paired phones while the app is not open and
/// starts the app hidden for a paired phone's signed request. Every build has its own label and folder, so a
/// tagged dev build may register it too. This is the only place that registers or removes it.
public struct MobileStandbyAgent {
    public static let plistName = "com.cmux.mobile-standby.plist"

    /// What Settings says about the login item.
    public enum Status: Equatable, Sendable {
        /// Not registered (the setting is off, or it does not apply).
        case off
        /// Registered and allowed: launchd runs the helper at login and keeps it running.
        case on
        /// The person turned cmux off in System Settings > General > Login Items.
        case needsApproval
        /// This build carries no helper plist.
        case notInBuild
        case failed(String)
        /// macOS was asked and has not answered yet.
        case checking
        /// macOS did not answer in time: nothing was changed, and whether the login item is there is not known.
        case unknown
    }

    /// The `SMAppService` calls, as a seam. Each may never return (``SystemServiceCall``), so none runs on the main thread.
    public struct Service: Sendable {
        var status: @Sendable () -> SMAppService.Status
        var register: @Sendable () throws -> Void
        var unregister: @Sendable () throws -> Void

        public init(status: @escaping @Sendable () -> SMAppService.Status, register: @escaping @Sendable () throws -> Void,
                    unregister: @escaping @Sendable () throws -> Void) {
            self.status = status
            self.register = register
            self.unregister = unregister
        }
    }

    var isBundled: @MainActor () -> Bool
    var service: Service
    let call: SystemServiceCall

    public init(isBundled: @escaping @MainActor () -> Bool, service: Service,
                call: SystemServiceCall = SystemServiceCall(owner: "iphone.standbyAgentCall")) {
        self.isBundled = isBundled
        self.service = service
        self.call = call
    }

    public static func app(bundle: Bundle = .main) -> MobileStandbyAgent {
        MobileStandbyAgent(
            isBundled: {
                let plist = bundle.bundleURL.appending(path: "Contents/Library/LaunchAgents/\(plistName)", directoryHint: .notDirectory)
                return FileManager.checked.fileExists(atPath: plist.path)
            },
            // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
            service: Service(status: { SMAppService.agent(plistName: plistName).status },
                             // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
                             register: { try SMAppService.agent(plistName: plistName).register() },
                             // concurrency-allow: SystemServiceCall runs it off the main thread, with a limit
                             unregister: { try SMAppService.agent(plistName: plistName).unregister() }))
    }

    /// Registers the login item when `on`, removes it when not. Idempotent. Removing it stops the helper at
    /// once (launchd ends the job), so turning the setting off never waits on hostd.
    ///
    /// macOS is asked off the main thread and with a limit (``SystemServiceCall``): while its login item service
    /// does not answer, this changes nothing and says ``Status/unknown``.
    @MainActor
    public func apply(_ on: Bool) async -> Status {
        if on, !isBundled() { return .notInBuild }
        do {
            guard let status = try await call.ask(service.status) else { return .unknown }
            guard on else {
                switch status {
                case .enabled, .requiresApproval:
                    guard try await call.ask(service.unregister) != nil else { return .unknown }
                default:
                    break
                }
                return .off
            }
            switch status {
            case .enabled:
                return .on
            case .requiresApproval:
                return .needsApproval
            default:
                guard try await call.ask(service.register) != nil,
                      let registered = try await call.ask(service.status) else { return .unknown }
                return registered == .requiresApproval ? .needsApproval : .on
            }
        } catch {
            return .failed(String(describing: error))
        }
    }
}
