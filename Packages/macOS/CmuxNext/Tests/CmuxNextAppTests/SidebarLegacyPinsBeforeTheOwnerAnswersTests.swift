@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSidebar
import Foundation
import Testing

/// The legacy Pinned list section (`SidebarTopProjection.legacy`) is for a daemon that does not serve the sidebar
/// layout. At a launch the app draws its snapshot before the daemon's handshake, and the layout's owner is not
/// reachable yet: read as "does not serve it", that drew every pinned workspace out of its group under a Pinned
/// heading until the handshake, then moved them back. An owner that has not answered yet keeps the layout's places.
@MainActor @Suite struct SidebarLegacyPinsBeforeTheOwnerAnswersTests {
    /// A layout owner that is not reachable and says whether its daemon serves the layout.
    @MainActor private final class Owner: SidebarLayoutRemote {
        struct Unreachable: Error {}

        let servesLayout: Bool?
        init(serves: Bool?) { servesLayout = serves }
        var isAvailable: Bool { false }
        var changeToken: UInt64 { 0 }
        func get() async throws -> SidebarLayoutDocument { throw Unreachable() }
        func update(_ op: SidebarLayoutOp, key: String) async throws -> SidebarLayoutDocument { throw Unreachable() }
    }

    private static func service(_ owner: Owner?) -> SidebarLayoutService {
        SidebarLayoutService(remote: owner, prototypeEnabled: { false })
    }

    private static func projection(_ layout: SidebarLayoutService) -> SidebarTopProjection {
        SidebarTopProjection.make(layout, machines: MachineRegistry(local: DaemonService()), room: nil)
    }

    @Test func anOwnerThatHasNotAnsweredYetKeepsTheLayoutsPlaces() {
        let layout = Self.service(Owner(serves: nil))
        #expect(layout.unavailableReason != nil, "edits are still refused until the owner is reachable")
        #expect(!layout.showsLegacyPins)
        #expect(Self.projection(layout) != .legacy, "the list drew the legacy Pinned section before the daemon answered")
    }

    @Test func anOwnerWhoseDaemonAnsweredWithoutTheLayoutDrawsTheLegacyPins() {
        let layout = Self.service(Owner(serves: false))
        #expect(layout.showsLegacyPins)
        #expect(Self.projection(layout) == .legacy)
    }

    @Test func anOwnerThatServesTheLayoutAndIsUnreachableNowKeepsTheLayoutsPlaces() {
        let layout = Self.service(Owner(serves: true))
        #expect(layout.unavailableReason != nil)
        #expect(!layout.showsLegacyPins)
        #expect(Self.projection(layout) != .legacy, "a disconnect drew the legacy Pinned section")
    }

    @Test func noOwnerDrawsTheLegacyPinsAsBefore() {
        let layout = Self.service(nil)
        #expect(layout.showsLegacyPins)
        #expect(Self.projection(layout) == .legacy)
    }

    @Test func theHomeDaemonHasNotAnsweredOnlyWhileItsLaunchSnapshotIsDrawn() {
        let serving = DaemonIdentity(capabilities: [DaemonCapabilities.sidebarLayout], generation: DaemonGeneration(rawValue: "serves"))
        let without = DaemonIdentity(capabilities: [], generation: DaemonGeneration(rawValue: "without"))
        let layout = DaemonCapabilities.sidebarLayout
        // No handshake yet, the launch snapshot drawn: not answered.
        #expect(DaemonStore.serves(layout, identity: nil, provisional: true) == nil)
        // No handshake and no snapshot: there is no daemon to wait for (a store nothing connects).
        #expect(DaemonStore.serves(layout, identity: nil, provisional: false) == false)
        // The handshake's answer stands, whatever the tree is, and through a disconnect (the identity is kept).
        #expect(DaemonStore.serves(layout, identity: serving, provisional: false) == true)
        #expect(DaemonStore.serves(layout, identity: serving, provisional: true) == true)
        #expect(DaemonStore.serves(layout, identity: without, provisional: false) == false)
    }
}
