import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextPages

/// A chat tab switched away from and back keeps its laid-out frame (Leo, 2026-11-15: "there is layout shift
/// here... why..."): its Chromium page is never told it is hidden, keeps its size, and reads as hidden to the
/// document. Detector for the class "a hidden page drops its frame and redraws on return" (cmuxterm-hq
/// docs/handbook/hidden-page-keeps-its-frame.md), with the frame-judged tab-switch/v1 harness
/// (scripts/measure/tab-switch.sh: 0 blank frames, 0 px shift).
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPageDrawnParkingTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static let size = NSRect(x: 0, y: 0, width: 800, height: 600)

    /// A painted chat in Chromium, shown in `host` of a window.
    private func chat() async throws -> (AgentPaneView, FakeChromiumPage, NSWindow, NSView) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file),
                                              pageHost: true, chromium: hosting))
        let page = try #require(view.page)
        await page.chromiumStart?.value
        let chromium = try #require(hosting.made.first)
        let window = NSWindow(contentRect: Self.size, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: Self.size)
        window.contentView = host
        view.frame = host.bounds
        host.addSubview(view)
        view.loadingView.leave(over: view.pageContent, fades: false)
        view.model.markPainted()
        return (view, chromium, window, host)
    }

    /// A page waiting off screen is nobody's sight, so its socket leaves its chat's stream and other chats' rows out
    /// (Leo: "Why should non visible thing even affect the renderer thread anyways?"): kept drawn after a switch, or
    /// in any other off-screen parking (Reopen's kept chat, the New Tab spare). A page drawing its first frame before
    /// it shows keeps its stream, and one back in its pane is seen again.
    @Test func aPageParkedOffScreenReadsUnseenToItsSocket() async throws {
        let (view, _, window, host) = try await chat()
        defer { view.page?.close(); window.close() }
        #expect(!AgentPaneFramePacer.parkedAway(view))
        #expect(AgentPageDrawnParking.park(view))
        #expect(AgentPaneFramePacer.parkedAway(view), "a chat kept drawn off screen still reads as seen")
        #expect(AgentPaneFramePacer.pageHidden(view) && AgentPaneFramePacer.nobodySees(view))
        _ = AgentPageDrawnParking.takeBack(view)
        host.addSubview(view)
        #expect(!AgentPaneFramePacer.parkedAway(view), "a chat back in its pane still reads as parked")

        let kept = PageOffscreenParking()
        host.addSubview(kept)
        kept.addSubview(view)
        #expect(AgentPaneFramePacer.parkedAway(view), "a page in an off-screen parking (Reopen, spare) reads as seen")
        kept.identifier = AgentPaneView.paintParkingID
        #expect(!AgentPaneFramePacer.parkedAway(view), "a page painting before it shows lost its stream")
        host.addSubview(view)
        kept.removeFromSuperview()
    }

    /// K switches away and back: the page is never hidden to Chromium (no blank frame on return), keeps its size
    /// (0 px shift), and is away to the document only while no pane shows it.
    @Test func aChatSwitchedAwayAndBackStaysDrawnAtItsSize() async throws {
        let (view, chromium, window, host) = try await chat()
        defer { view.page?.close(); window.close() }
        let start = chromium.visibility.count
        for round in 0..<8 {
            #expect(AgentPageDrawnParking.park(view), "round \(round): a painted Chromium chat was not kept drawn")
            #expect(view.page?.isDrawnAway == true)
            #expect(!view.isHiddenOrHasHiddenAncestor)
            #expect(!view.isShownToPerson, "round \(round): a chat waiting off screen still counts as shown (question keys, dialogs, held keys)")
            #expect(view.frame.size == Self.size.size, "round \(round): the parked chat changed size (it lays out again on return)")
            guard case .drawn = AgentPageDrawnParking.takeBack(view) else {
                Issue.record("round \(round): the chat did not come back drawn")
                return
            }
            host.addSubview(view)
            view.frame = host.bounds
            #expect(view.page?.isDrawnAway == false)
            #expect(view.isShownToPerson)
        }
        #expect(!chromium.visibility.dropFirst(start).contains(false), "a switch told Chromium the chat is hidden: it drops its frame")
        #expect(AgentPageDrawnParking.of(window)?.drawnCount == 0)
    }

    /// Undo of a closed chat workspace showed it with its chat body blank: the chat's page left its window (the closed
    /// workspace's teardown took it out before its tab was let go), which drops a Chromium page's frame, and Reopen
    /// Closed put it in the new workspace's pane still counted as painted, so the window's hold showed that workspace at
    /// once. Out of its window, a chat that drew counts as unpainted in its new host until it draws there.
    @Test func aChatThatLeftItsWindowWaitsToDrawInItsNewHost() async throws {
        let (view, _, window, host) = try await chat()
        defer { view.page?.close(); window.close() }
        view.needsLayout = true
        host.layoutSubtreeIfNeeded()
        #expect(UnpaintedPages(in: host).pages.isEmpty, "a chat drawn in its window counts as unpainted")
        view.removeFromSuperview()
        let reopened = NSView(frame: Self.size)
        window.contentView = reopened
        view.frame = reopened.bounds
        reopened.addSubview(view)
        #expect(view.neverPainted && UnpaintedPages(in: reopened).pages.count == 1,
                "a chat back from outside its window counts as painted before it drew in its new host: the hold shows it blank")
        var drawn = false
        view.whenFirstPainted { drawn = true }
        reopened.layoutSubtreeIfNeeded()
        for _ in 0..<500 where !drawn { try await Task.sleep(for: .milliseconds(2)) }
        #expect(drawn && !view.neverPainted && UnpaintedPages(in: reopened).pages.isEmpty, "the chat never counted as painted after it drew in its new host")
    }

    /// Bounded per window: past ``AgentPageDrawnParking/limit`` the oldest goes hidden, its last frame pictured,
    /// and its return hands that picture to the pane.
    @Test func pastTheLimitTheOldestGoesHiddenWithItsPicture() async throws {
        var chats: [(AgentPaneView, FakeChromiumPage, NSWindow, NSView)] = []
        for _ in 0...AgentPageDrawnParking.limit { chats.append(try await chat()) }
        let (_, _, window, host) = chats[0]
        defer { for chat in chats { chat.0.page?.close(); chat.2.close() } }
        for chat in chats.dropFirst() {
            chat.0.removeFromSuperview()
            chat.0.frame = host.bounds
            host.addSubview(chat.0)
        }
        let picture = NSImage(size: Self.size.size)
        #expect(AgentPageDrawnParking.park(chats[0].0))
        let keeper = try #require(AgentPageDrawnParking.of(window))
        keeper.snapshotOverride = { _ in picture }
        for chat in chats.dropFirst() { #expect(AgentPageDrawnParking.park(chat.0)) }
        let oldest = chats[0].0
        for _ in 0..<100 where !oldest.isHidden { await Task.yield() }
        #expect(oldest.isHidden, "the oldest chat past the window's limit kept drawing")
        #expect(chats[0].1.visibility.last == false)
        #expect(keeper.drawnCount == AgentPageDrawnParking.limit)
        #expect(oldest.window === window)
        guard case .hidden(let cover) = AgentPageDrawnParking.takeBack(oldest) else {
            Issue.record("a chat gone hidden came back as drawn")
            return
        }
        #expect(cover === picture, "the chat gone hidden lost its last frame")
    }

    /// A picture that never comes (a hung renderer) does not keep the chat drawn past the limit: past
    /// ``AgentPageDrawnParking/pictureDeadline`` it goes hidden with no picture, so the window's drawn count stays bounded.
    @Test func aPictureThatNeverComesStillHidesTheChat() async throws {
        var chats: [(AgentPaneView, FakeChromiumPage, NSWindow, NSView)] = []
        for _ in 0...AgentPageDrawnParking.limit { chats.append(try await chat()) }
        let (_, _, window, host) = chats[0]
        defer { for chat in chats { chat.0.page?.close(); chat.2.close() } }
        for chat in chats.dropFirst() {
            chat.0.removeFromSuperview()
            chat.0.frame = host.bounds
            host.addSubview(chat.0)
        }
        #expect(AgentPageDrawnParking.park(chats[0].0))
        let keeper = try #require(AgentPageDrawnParking.of(window))
        keeper.snapshotOverride = { _ in
            try? await Task.sleep(for: .seconds(30))
            return NSImage(size: Self.size.size)
        }
        for chat in chats.dropFirst() { #expect(AgentPageDrawnParking.park(chat.0)) }
        let oldest = chats[0].0
        let clock = ContinuousClock()
        let end = clock.now + AgentPageDrawnParking.pictureDeadline + .seconds(3)
        while !oldest.isHidden, clock.now < end { try await Task.sleep(for: .milliseconds(50)) }
        #expect(oldest.isHidden, "a chat whose picture never came kept drawing off screen")
        guard case .hidden(let cover) = AgentPageDrawnParking.takeBack(oldest) else {
            Issue.record("a chat gone hidden came back as drawn")
            return
        }
        #expect(cover == nil)
    }

    /// A chat that leaves the keep by another path (its tab closed while it waited, and the closed-tab retirer moved it;
    /// Reopen Closed brings it back from there) is no longer away to its document.
    @Test func aChatMovedOutOfTheKeepIsNoLongerAway() async throws {
        let (view, _, window, host) = try await chat()
        defer { view.page?.close(); window.close() }
        #expect(AgentPageDrawnParking.park(view))
        #expect(view.page?.isDrawnAway == true)
        let elsewhere = NSView(frame: Self.size)
        host.addSubview(elsewhere)
        elsewhere.addSubview(view)
        #expect(view.page?.isDrawnAway == false, "a chat moved out of the keep stayed hidden to its document")
    }

    /// A New Tab page, or a chat that never painted, is not kept: the pane hides it as before.
    @Test func onlyPaintedChatsAreKept() async throws {
        let (view, _, window, _) = try await chat()
        defer { view.page?.close(); window.close() }
        view.isHidden = true
        #expect(!AgentPageDrawnParking.park(view), "a hidden chat was moved")
        #expect(AgentPageDrawnParking.of(window) == nil)
    }
}
