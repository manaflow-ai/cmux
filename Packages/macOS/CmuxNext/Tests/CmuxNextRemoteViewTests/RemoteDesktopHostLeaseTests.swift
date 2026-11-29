import Foundation
@testable import CmuxNextRemoteView
import Testing

/// cmux issue 66880: a Cloud machine's `cmux-rd` host serves one viewer at a time, in the order they
/// connected, so the app's second viewer of the same machine (the Chief chat's popup, the profile's
/// Computer tab, the Cloud Machine desktop tab) sat on "Connecting…" behind the first. The leases give
/// the host to one of them: an open desktop tab first, else the newest watcher. And a watching feed
/// whose path drops dials again by itself (it had no reconnect at all).
@MainActor
@Suite(.serialized) struct RemoteDesktopHostLeaseTests {
    @Test func theNewestWatcherHoldsAndAnOpenTabOutranksEveryWatcher() {
        let leases = RemoteDesktopHostLeases()
        var popup: [Bool] = [], profile: [Bool] = []
        let first = leases.add(machine: "vm_A") { popup.append($0) }
        #expect(popup == [true], "a lone watcher holds the host")
        let second = leases.add(machine: "VM_a") { profile.append($0) }
        #expect(popup == [true, false], "the newer watcher of the same machine takes it")
        #expect(profile == [true])
        leases.tabLinkOpened(machine: "vm_a")
        #expect(profile == [true, false], "a desktop tab's dial makes every watcher let go first")
        #expect(leases.holderDescription(machine: "vm_a") == "tab")
        leases.tabLinkOpened(machine: "vm_a")
        leases.tabLinkClosed(machine: "vm_a")
        #expect(profile == [true, false], "a second link of the tab still holds it")
        leases.tabLinkClosed(machine: "vm_a")
        #expect(profile == [true, false, true], "the tab's end gives it back to the newest watcher")
        leases.remove(second)
        #expect(popup == [true, false, true], "and its end to the one before")
        leases.remove(first)
        #expect(leases.holderDescription(machine: "vm_a") == "none")
    }

    @Test func anotherMachinesTabTakesNothing() {
        let leases = RemoteDesktopHostLeases()
        var holds: [Bool] = []
        let watcher = leases.add(machine: "vm_a") { holds.append($0) }
        leases.tabLinkOpened(machine: "vm_b")
        leases.tabLinkClosed(machine: "vm_b")
        leases.tabLinkClosed(machine: "vm_a")
        #expect(holds == [true])
        leases.remove(watcher)
    }

    /// Before: the watching feed's pane had no reconnect handler, so a lost path stayed lost (the Chief's
    /// computer fell back to polled stills for good). Now it dials again on a new transport.
    @Test func aWatchingFeedDialsAgainAfterItsPathIsLost() async throws {
        let leases = RemoteDesktopHostLeases()
        let dials = Dials()
        let feed = try #require(RemoteDesktopWatchFeed(name: "vm", machine: "vm_a", hosts: leases, agentActs: { false },
                                                       connect: { dials.transport() }))
        #expect(feed.holdsHost)
        try await until { dials.opened >= 3 }
        #expect(feed.drops >= 2, "every drop is counted (and logged with its reason)")
        #expect(!feed.isLive)
        feed.stop()
        let after = dials.opened
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(dials.opened == after, "a stopped feed dials no more")
    }

    /// A watcher that does not hold the host never dials it, so it cannot queue at the host ahead of the
    /// desktop tab; it dials once the tab's session ends.
    @Test func aWatcherDialsOnlyWhileItHoldsTheHost() async throws {
        let leases = RemoteDesktopHostLeases()
        let dials = Dials()
        leases.tabLinkOpened(machine: "vm_a")
        let feed = try #require(RemoteDesktopWatchFeed(name: "vm", machine: "vm_a", hosts: leases, agentActs: { false },
                                                       connect: { dials.transport() }))
        try await Task.sleep(for: .milliseconds(300))
        #expect(!feed.holdsHost)
        #expect(dials.opened == 0)
        leases.tabLinkClosed(machine: "vm_a")
        #expect(feed.holdsHost)
        try await until { dials.opened >= 1 }
        feed.stop()
    }

    /// A tab's carrier holds the host from before its dial until its path ends, even one that never opens.
    @Test func aTabsCarrierHoldsTheHostUntilItsPathEnds() async throws {
        let leases = RemoteDesktopHostLeases()
        var holds: [Bool] = []
        let watcher = leases.add(machine: "vm_a") { holds.append($0) }
        let carrier = RemoteRdStreamCarrier(holding: leases.link(machine: "vm_a"), reportingOpen: { _ in
            try await Task.sleep(for: .milliseconds(200))
            throw CancellationError()
        })
        carrier.start(queue: DispatchQueue(label: "test.carrier")) { _ in }
        try await until { holds == [true, false] }
        #expect(leases.holderDescription(machine: "vm_a") == "tab")
        try await until { holds == [true, false, true] }
        #expect(leases.holderDescription(machine: "vm_a") == "watcher 0")
        leases.remove(watcher)
    }

    /// Transports whose path never opens, counting each dial.
    private final class Dials: @unchecked Sendable {
        private struct NoLink: Error, CustomStringConvertible {
            var description: String { "no link to the machine" }
        }

        // carve-out: a test counter the carrier's open bumps off the main actor.
        private let lock = NSLock()
        private var count = 0
        var opened: Int { lock.withLock { count } }

        func transport() -> RemoteRdStreamTransport? {
            let carrier = RemoteRdStreamCarrier(open: { [self] in
                lock.withLock { count += 1 }
                throw NoLink()
            })
            return RemoteRdStreamTransport(carrier: carrier, hello: RemoteRdHello.cloudDesktop(install: "test"), startKey: "k")
        }
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(25)) }
        #expect(condition())
    }
}
