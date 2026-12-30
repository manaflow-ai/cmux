#if DEBUG
import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Wave 29E regression suite for Chromium agent tab-switch clear ordering, drawn parking capacity,
/// in-flight snapshot races, and orphaned 60 Hz page-shown timer cleanup.
@MainActor @Suite(.serialized, .closesItsWindows)
struct AgentTabSwitchClearAndParkingTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class OrderingCoverHost: NSView, AgentPaneMoveCoverHost {
        var launchImageView: NSView?
        var launchImageInvokesResizeCallback = false
        var onLaunchImageCleared: (() -> Void)?
        var events: [String] = []

        func showLaunchImage(_ image: NSImage, at _: CGRect?, limit: Duration) {
            let view = NSView(frame: bounds)
            addSubview(view, positioned: .below, relativeTo: nil)
            launchImageView = view
        }

        func clearLaunchImage(ifShowing image: NSView) {
            guard launchImageView === image else { return }
            events.append("clearLaunchImage")
            launchImageView?.removeFromSuperview()
            launchImageView = nil
            let cleared = onLaunchImageCleared
            onLaunchImageCleared = nil
            cleared?()
        }
    }

    private static let size = NSSize(width: 800, height: 600)

    private func makeChat(painted: Bool) async throws -> (AgentPaneView, FakeChromiumPage, NSWindow, NSView) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), sessionId: "wave29e"),
                                              source: .bundled(file), pageHost: true, testRoot: true, chromium: hosting))
        let page = try #require(view.page)
        await page.chromiumStart?.value
        let chromium = try #require(hosting.made.last)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: .titled,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(origin: .zero, size: Self.size))
        window.contentView = host
        view.frame = host.bounds
        host.addSubview(view)
        view.layoutSubtreeIfNeeded()
        if painted {
            view.loadingView.leave(over: view.pageContent, fades: false)
            view.model.markPainted()
        }
        return (view, chromium, window, host)
    }

    @Test(.timeLimit(.minutes(1)))
    func drawnParkingKeepsFourParkedChatsInstantAcrossFiveTabCycle() async throws {
        #expect(AgentPageDrawnParking.limit >= 4)
        var chats: [(AgentPaneView, FakeChromiumPage, NSWindow, NSView)] = []
        for _ in 0..<5 { chats.append(try await makeChat(painted: true)) }
        let (_, _, window, host) = chats[0]
        defer { for chat in chats { chat.0.page?.close(); chat.2.close() } }
        for chat in chats.dropFirst() {
            chat.0.removeFromSuperview()
            chat.0.frame = host.bounds
            host.addSubview(chat.0)
        }

        // Park 4 tabs while 1 remains active in the pane, then cycle across all 5 tabs twice.
        var active = chats[0].0
        for index in 1..<5 {
            #expect(AgentPageDrawnParking.park(active))
            active = chats[index].0
        }
        let keeper = try #require(AgentPageDrawnParking.of(window))
        var snapshotsTaken = 0
        keeper.snapshotOverride = { _ in snapshotsTaken += 1; return NSImage(size: Self.size) }

        for round in 0..<2 {
            for index in 0..<5 {
                let next = chats[index].0
                if next === active { continue }
                #expect(AgentPageDrawnParking.isHolding(next), "round \(round) idx \(index): incoming chat must be held in drawn parking")
                guard case .drawn = AgentPageDrawnParking.takeBack(next) else {
                    Issue.record("round \(round) idx \(index): expected instant .drawn return in 5-tab cycle")
                    return
                }
                host.addSubview(next)
                next.frame = host.bounds
                #expect(AgentPageDrawnParking.park(active), "round \(round) idx \(index): failed to park active chat")
                active = next
            }
        }
        #expect(snapshotsTaken == 0, "5-tab cycle should never trigger drawn-parking eviction snapshots (got \(snapshotsTaken))")
    }

    @Test(.timeLimit(.minutes(1)))
    func takingBackChatDuringInFlightSnapshotReturnsDrawnImmediately() async throws {
        var chats: [(AgentPaneView, FakeChromiumPage, NSWindow, NSView)] = []
        for _ in 0...AgentPageDrawnParking.limit { chats.append(try await makeChat(painted: true)) }
        let (oldest, _, window, host) = chats[0]
        defer { for chat in chats { chat.0.page?.close(); chat.2.close() } }
        for chat in chats.dropFirst() {
            chat.0.removeFromSuperview()
            chat.0.frame = host.bounds
            host.addSubview(chat.0)
        }

        #expect(AgentPageDrawnParking.park(oldest))
        let keeper = try #require(AgentPageDrawnParking.of(window))
        keeper.snapshotOverride = { _ in
            try? await Task.sleep(for: .seconds(5))
            return NSImage(size: Self.size)
        }
        for chat in chats.dropFirst() { #expect(AgentPageDrawnParking.park(chat.0)) }

        // Oldest has started goHidden() asynchronously, but is still unhidden/drawn.
        #expect(!oldest.isHidden)
        guard case .drawn = AgentPageDrawnParking.takeBack(oldest) else {
            Issue.record("taking back a chat while its goHidden snapshot is still in flight must return .drawn")
            return
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func showMovedChromiumPageClearsCoverBeforeMovingChromiumWindowInPlace() async throws {
        var chats: [(AgentPaneView, FakeChromiumPage, NSWindow, NSView)] = []
        for _ in 0...AgentPageDrawnParking.limit { chats.append(try await makeChat(painted: true)) }
        let (oldest, _, window, host) = chats[0]
        defer { for chat in chats { chat.0.page?.close(); chat.2.close() } }
        for chat in chats.dropFirst() {
            chat.0.removeFromSuperview()
            chat.0.frame = host.bounds
            host.addSubview(chat.0)
        }

        let picture = NSImage(size: Self.size)
        #expect(AgentPageDrawnParking.park(oldest))
        let keeper = try #require(AgentPageDrawnParking.of(window))
        keeper.snapshotOverride = { _ in picture }
        for chat in chats.dropFirst() { #expect(AgentPageDrawnParking.park(chat.0)) }
        for _ in 0..<100 where !oldest.isHidden { await Task.yield() }
        try #require(oldest.isHidden)

        let cover = OrderingCoverHost(frame: host.bounds)
        host.addSubview(cover)
        let installed = AgentPageDrawnParking.install(oldest, in: cover, at: cover.bounds, fills: true, cover: cover)
        try #require(installed && cover.launchImageView != nil)

        var windowMoveSawCoverStillPresent = false
        let token = NotificationCenter.default.addObserver(forName: Notification.Name("CmuxBrowserChildWindowPagesNeedUpdate"), object: window, queue: nil) { _ in
            MainActor.assumeIsolated {
                // Only record moves once the page is returning in place (`!oldest.holdsPageAway`).
                if !oldest.holdsPageAway {
                    if cover.launchImageView != nil { windowMoveSawCoverStillPresent = true }
                    cover.events.append("chromiumWindowMovedInPlace")
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        oldest.layoutSubtreeIfNeeded()
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while (oldest.holdsPageAway || cover.launchImageView != nil), clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!oldest.holdsPageAway && cover.launchImageView == nil)
        #expect(!windowMoveSawCoverStillPresent, "Chromium child window moved in place while launchImageView was still present: \(cover.events)")
        let clearIdx = cover.events.firstIndex(of: "clearLaunchImage")
        let moveIdx = cover.events.firstIndex(of: "chromiumWindowMovedInPlace")
        #expect(clearIdx != nil && moveIdx != nil && clearIdx! < moveIdx!, "expected clearLaunchImage before chromiumWindowMovedInPlace, got \(cover.events)")
    }

    @Test(.timeLimit(.minutes(1)))
    func whenPageDrawsInPlaceBacksOffWhileHiddenAndResumesOnReveal() async throws {
        let (view, _, window, _) = try await makeChat(painted: true)
        defer { view.page?.close(); window.close() }
        view.isHidden = true

        var fired = false
        view.whenPageDrawsInPlace(limit: .seconds(30)) { fired = true }
        try await Task.sleep(for: .milliseconds(80))
        #expect(!fired, "hidden view must not clear its cover while hidden")

        // Revealing the tab resumes the wait cleanly so a restored chat's saved picture is never stranded.
        view.isHidden = false
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !fired, clock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        #expect(fired, "revealed view must resume and clear its cover once back in place")
    }
}
#endif
