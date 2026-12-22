import CmuxMobileNotifications
import Foundation

/// The Share extension's files in the App Group the app and its extensions share (``PushAppGroup``):
/// the inbox of shares, the destinations snapshot and the recents. Nil in a build signed without
/// the group: the extension then says this build cannot hand files to cmux.
public struct ShareSpace: Sendable {
    public var inbox: ShareInbox
    public var snapshot: ShareSnapshotStore
    public var recents: ShareRecentsStore

    public init(directory: URL) {
        inbox = ShareInbox(groupDirectory: directory)
        snapshot = ShareSnapshotStore(directory: directory)
        recents = ShareRecentsStore(directory: directory)
    }

    public init?(group: PushAppGroup?) {
        guard let group else { return nil }
        self.init(directory: group.directory)
    }

    /// Info.plist `CmuxMobileShareAppGroup`: `group.<app bundle id>` in every build, also one
    /// built without the App Group (a fleet device build that is signed on the Mac it installs from).
    public static let infoKey = "CmuxMobileShareAppGroup"

    /// The running build's resolver: the group only when the executable's own signature names it
    /// (never a container lookup for a group it is not entitled to: that synchronous XPC once hung
    /// a launch past the watchdog, verify/rich-push.md), resolved once off the main thread.
    public static let resolver = PushAppGroupResolver(environment: environment(bundle: .main))

    static func environment(bundle: Bundle) -> PushAppGroupResolver.Environment {
        let live = PushAppGroupResolver.Environment.live(bundle: bundle)
        let identifier = bundle.object(forInfoDictionaryKey: infoKey) as? String
        return PushAppGroupResolver.Environment(
            configuredIdentifier: { identifier },
            // Unreadable entitlements are no group: the Info key is set in builds without one.
            entitledGroups: { live.entitledGroups() ?? [] },
            containerURL: live.containerURL
        )
    }

    /// The running build's space, resolved off the main thread; nil when it is not signed with the group.
    public static func resolved(timeout: Duration = PushAppGroupResolver.defaultTimeout) async -> ShareSpace? {
        ShareSpace(group: await resolver.resolved(timeout: timeout))
    }

    /// Sign-out: every share waiting, the list of chats and the recents.
    public func removeAll() {
        inbox.removeAll()
        snapshot.remove()
        recents.remove()
    }
}
