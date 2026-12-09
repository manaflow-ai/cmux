import CmuxNextCompat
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
    }

    /// The `SMAppService` calls, as a seam.
    public struct Service {
        var status: @MainActor () -> SMAppService.Status
        var register: @MainActor () throws -> Void
        var unregister: @MainActor () throws -> Void

        public init(status: @escaping @MainActor () -> SMAppService.Status, register: @escaping @MainActor () throws -> Void,
                    unregister: @escaping @MainActor () throws -> Void) {
            self.status = status
            self.register = register
            self.unregister = unregister
        }
    }

    var isBundled: @MainActor () -> Bool
    var service: Service

    public init(isBundled: @escaping @MainActor () -> Bool, service: Service) {
        self.isBundled = isBundled
        self.service = service
    }

    public static func app(bundle: Bundle = .main) -> MobileStandbyAgent {
        MobileStandbyAgent(
            isBundled: {
                let plist = bundle.bundleURL.appending(path: "Contents/Library/LaunchAgents/\(plistName)", directoryHint: .notDirectory)
                return FileManager.checked.fileExists(atPath: plist.path)
            },
            service: Service(status: { SMAppService.agent(plistName: plistName).status },
                             register: { try SMAppService.agent(plistName: plistName).register() },
                             unregister: { try SMAppService.agent(plistName: plistName).unregister() }))
    }

    /// Registers the login item when `on`, removes it when not. Idempotent. Removing it stops the helper at
    /// once (launchd ends the job), so turning the setting off never waits on hostd.
    @MainActor
    public func apply(_ on: Bool) -> Status {
        guard on else {
            switch service.status() {
            case .enabled, .requiresApproval:
                do { try service.unregister() } catch { return .failed(String(describing: error)) }
            default:
                break
            }
            return .off
        }
        guard isBundled() else { return .notInBuild }
        switch service.status() {
        case .enabled:
            return .on
        case .requiresApproval:
            return .needsApproval
        default:
            do {
                try service.register()
            } catch {
                return .failed(String(describing: error))
            }
            return service.status() == .requiresApproval ? .needsApproval : .on
        }
    }
}
