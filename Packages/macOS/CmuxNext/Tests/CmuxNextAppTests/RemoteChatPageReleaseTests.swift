@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextHibernation
import CmuxNextSettings
import CmuxNextTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// A hidden idle chat of another machine lets its page go as one of this Mac does (RFD 0242), while
/// its machine can build the page again; a page-less wire keeps its turn state and names until the
/// page is shown again. An unreachable machine's chat keeps its page (it holds the transcript).
@MainActor @Suite(.serialized, .closesItsWindows)
struct RemoteChatPageReleaseTests {
    typealias Rig = AgentPageHibernationTests.Rig
    static let otherMac = "install:remote-page-release-other-mac"

    /// A remote wire that records what it was sent; ``drop()`` ends it as a lost link does.
    final class FakeWire: AcpmuxPaneWire, @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [String] = []
        private var ended = false
        private var closer: (@Sendable (Int, String) -> Void)?
        var sent: [String] { lock.withLock { frames } }
        var cancelled: Bool { lock.withLock { ended } }

        func open(onFrame: @escaping @Sendable (String) -> Void, onClose: @escaping @Sendable (Int, String) -> Void) async throws {
            lock.withLock { closer = onClose }
        }
        func send(_ text: String, completion: @escaping @Sendable (Bool) -> Void) {
            lock.withLock { frames.append(text) }
            completion(true)
        }
        func cancel(code: Int, reason: String) { lock.withLock { ended = true } }
        func drop() { lock.withLock { closer }?(1006, "link dropped") }
    }

    final class Wires: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [FakeWire] = []
        var all: [FakeWire] { lock.withLock { made } }
        func make() -> FakeWire {
            let wire = FakeWire()
            lock.withLock { made.append(wire) }
            return wire
        }
    }

    @MainActor final class Reachable { var value = true }

    /// The rig with another machine's chats: their pane host is the mock one, the release check says
    /// `reachable`, and each watch attaches a ``FakeWire``.
    static func remoteRig(_ reachable: Reachable) -> (Rig, Wires) {
        let rig = Rig()
        rig.tabs.remoteHost = { [tabs = rig.tabs] _ in tabs.host }
        rig.hibernation.remoteMayRelease = { _ in reachable.value }
        let wires = Wires()
        rig.hibernation.remoteWatches.route = { _ in AgentPaneRemoteRoute(machine: "other-mac") { wires.make() } }
        rig.hibernation.remoteWatches.backoff = Backoff(initial: .milliseconds(10), maximum: .milliseconds(10))
        rig.hibernation.update(setting: BrowserHibernationSetting(mode: .moderate), pressure: .normal)
        return (rig, wires)
    }

    /// A chat of another machine on `session`, shown in a pane, then hidden (as ``Rig/hiddenChat(_:session:)``).
    static func hiddenRemoteChat(_ rig: Rig, _ key: String, session: String) throws -> AgentPaneView {
        rig.records[key] = AgentSessionRef(host: otherMac, hostName: "Other Mac", session: session, harness: "claude")
        let view = try #require(rig.tabs.view(for: key), "no page for \(key)")
        rig.window.contentView?.addSubview(view)
        rig.rendering.insert(key)
        rig.hibernation.sync { rig.rendering.contains($0) }
        rig.rendering.remove(key)
        rig.hibernation.sync { rig.rendering.contains($0) }
        view.removeFromSuperview()
        return view
    }

    static func waitFor(_ done: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !done(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func aHiddenIdleRemoteChatLetsItsPageGoAndKeepsAPageLessWatchUntilShown() async throws {
        let (rig, wires) = Self.remoteRig(Reachable())
        defer { rig.window.closeAfterTest() }
        let page = try Self.hiddenRemoteChat(rig, "tab_far", session: "s-far")
        #expect(rig.hibernation.pageIsRemoteChat("tab_far"))
        #expect(rig.hibernation.recycleExemption("tab_far") == "another machine's chat")

        rig.advance(minutes: HiddenChatPages<AgentPageHibernation>.idleRelease / 60 + 1)
        await rig.settle { rig.tabs.existingView("tab_far") == nil }
        #expect(rig.tabs.existingView("tab_far") == nil, "a hidden idle remote chat kept its page")
        #expect(rig.displaced == ["tab_far"])

        // Released: a page-less wire watches the chat, as the page's first read does.
        #expect(rig.hibernation.remoteWatches.watched.contains("tab_far"))
        await Self.waitFor { wires.all.first?.sent.isEmpty == false }
        let wire = try #require(wires.all.first, "the watch made no wire")
        #expect(wire.sent == [ReleasedRemoteChatWatches.watchFrame])

        // Shown again: a new page on the same chat, and its own wire takes over from the watch.
        let rebuilt = try #require(rig.tabs.view(for: "tab_far"))
        #expect(rebuilt !== page)
        #expect(rebuilt.model.sessionId == "s-far")
        rig.hibernation.sync { _ in true }
        #expect(rig.hibernation.remoteWatches.watched.isEmpty, "the watch outlived the rebuilt page")
        #expect(wire.cancelled)
    }

    @Test func anUnreachableMachinesChatKeepsItsPage() async throws {
        let reachable = Reachable()
        reachable.value = false
        let (rig, wires) = Self.remoteRig(reachable)
        defer { rig.window.closeAfterTest() }
        let page = try Self.hiddenRemoteChat(rig, "tab_offline", session: "s-offline")
        rig.advance(minutes: 61)
        await rig.settle { false }
        #expect(rig.tabs.existingView("tab_offline") === page, "a chat whose machine cannot build it again lost its page")
        #expect(rig.hibernation.remoteWatches.watched.isEmpty)
        #expect(wires.all.isEmpty)
    }

    @Test func aPinnedOrBusyRemoteChatKeepsItsPage() async throws {
        let (rig, _) = Self.remoteRig(Reachable())
        defer { rig.window.closeAfterTest() }
        rig.hibernation.isPinned = { $0 == "tab_pinned" }
        let pinned = try Self.hiddenRemoteChat(rig, "tab_pinned", session: "s-pinned")
        let busy = try Self.hiddenRemoteChat(rig, "tab_working", session: "s-working")
        rig.turns.setState(.working, session: "s-working")
        rig.advance(minutes: 61)
        await rig.settle { false }
        #expect(rig.tabs.existingView("tab_pinned") === pinned, "a pinned remote chat lost its page")
        #expect(rig.tabs.existingView("tab_working") === busy, "a working remote chat lost its page")
        #expect(rig.hibernation.keepsPage("tab_working") == .agentBusy)
    }

    @Test func aDroppedWatchAttachesAgainAndClosingTheTabEndsIt() async throws {
        let (rig, wires) = Self.remoteRig(Reachable())
        defer { rig.window.closeAfterTest() }
        _ = try Self.hiddenRemoteChat(rig, "tab_drop", session: "s-drop")
        rig.advance(minutes: 61)
        await rig.settle { rig.tabs.existingView("tab_drop") == nil }
        await Self.waitFor { wires.all.first?.sent.isEmpty == false }
        let first = try #require(wires.all.first)

        first.drop()
        await Self.waitFor { wires.all.count == 2 && wires.all[1].sent.isEmpty == false }
        #expect(wires.all.count == 2, "a dropped watch did not attach again")
        #expect(wires.all.last?.sent == [ReleasedRemoteChatWatches.watchFrame])

        // The tab goes: its watch ends.
        rig.records["tab_drop"] = nil
        rig.hibernation.sync { _ in false }
        #expect(rig.hibernation.remoteWatches.watched.isEmpty)
        #expect(wires.all.last?.cancelled == true)
    }
}
