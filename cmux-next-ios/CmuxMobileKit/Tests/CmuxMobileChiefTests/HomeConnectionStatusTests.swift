import CmuxMobileModel
import Testing
@testable import CmuxMobileChief

/// CMUX-489, reworked 2026-11-13: Home says its list is not live in the Workspaces tab's words
/// (the navigation subtitle over kept rows, Workspaces' empty states without them), not a card.
@Suite struct HomeConnectionStatusTests {
    @Test func aLiveListSaysNothing() {
        #expect(HomeConnectionStatus.make(linkDown: false, macOnline: true, failed: false, retrying: false, macName: "Studio") == nil)
    }

    @Test func aDroppedLinkMarksTheKeptRowsAsWorkspacesDoes() throws {
        let status = try #require(HomeConnectionStatus.make(linkDown: true, macOnline: true, failed: false, retrying: false, macName: "Studio"))
        #expect(status.kind == .unreachable)
        #expect(status.detail == "Offline · last known")
        let empty = try #require(status.empty)
        #expect(empty.title == "Can't connect to Studio")
        #expect(empty.message == "Studio is online, but this iPhone can't reach it.")
        #expect(empty.canRetry)
        #expect(empty.symbol == "desktopcomputer.trianglebadge.exclamationmark")
    }

    @Test func anOfflineMacHasNothingToDial() throws {
        let status = try #require(HomeConnectionStatus.make(linkDown: true, macOnline: false, failed: true, retrying: false, macName: "Studio"))
        #expect(status.kind == .macOffline)
        let empty = try #require(status.empty)
        #expect(empty.title == "Studio is offline")
        #expect(empty.symbol == "moon.zzz")
        #expect(!empty.canRetry)
    }

    /// I37: Home's offline Mac says what Workspaces says (one ``MacOfflineCopy``).
    @Test func anOfflineMacSaysWhatWorkspacesSays() throws {
        let empty = try #require(HomeConnectionStatus.make(linkDown: true, macOnline: false, failed: false, retrying: false, macName: "Studio")?.empty)
        let copy = MacOfflineCopy(macName: "Studio", shows: .conversations)
        #expect(empty.title == copy.title)
        #expect(empty.message == copy.message)
        #expect(empty.symbol == MacOfflineCopy.symbol)
        #expect(!empty.canRetry)
    }

    /// A Mac that said why it went offline: Home says why, in Workspaces' words for that Mac, with
    /// the reason's glyph (the moon only for a Mac that said it sleeps).
    @Test func anOfflineMacSaysWhyAsWorkspacesDoes() throws {
        for reason in MacOfflineReason.allCases {
            let status = try #require(HomeConnectionStatus.make(linkDown: true, macOnline: false, failed: false, retrying: false,
                                                                macName: "Studio", macOfflineReason: reason))
            #expect(status.kind == .macOffline)
            let empty = try #require(status.empty)
            let copy = MacOfflineCopy(macName: "Studio", shows: .conversations, reason: reason)
            #expect(empty.title == copy.title)
            #expect(empty.message == copy.message)
            #expect(empty.symbol == reason.symbol)
            #expect(!empty.canRetry)
        }
        let quit = try #require(HomeConnectionStatus.make(linkDown: true, macOnline: false, failed: false, retrying: false,
                                                          macName: "Studio", macOfflineReason: .quit)?.empty)
        #expect(quit.title == "cmux isn't open on Studio")
        #expect(quit.message == "Open cmux on Studio to use it from here.")
        // A reason never turns an online Mac's dropped link into "offline".
        let online = try #require(HomeConnectionStatus.make(linkDown: true, macOnline: true, failed: false, retrying: false,
                                                            macName: "Studio", macOfflineReason: .quit))
        #expect(online.kind == .unreachable)
    }

    @Test func aFailedReadSaysItInWorkspacesWords() throws {
        let status = try #require(HomeConnectionStatus.make(linkDown: false, macOnline: true, failed: true, retrying: false, macName: "Studio"))
        #expect(status.kind == .failed)
        #expect(status.detail == "Couldn't refresh · last known")
        let empty = try #require(status.empty)
        #expect(empty.title == "Couldn't load conversations")
        #expect(empty.message == "Can't reach Studio right now. It reconnects on its own.")
    }

    @Test func anUnnamedMacStartsASentenceCapitalized() throws {
        let asleep = try #require(HomeConnectionStatus.make(linkDown: true, macOnline: false, failed: false, retrying: false, macName: nil))
        #expect(asleep.empty?.title == "Your Mac is offline")
        let unreachable = try #require(HomeConnectionStatus.make(linkDown: true, macOnline: true, failed: false, retrying: false, macName: nil))
        #expect(unreachable.empty?.title == "Can't connect to your Mac")
        #expect(unreachable.empty?.message == "Your Mac is online, but this iPhone can't reach it.")
    }

    @Test func aRetryKeepsItsStateAndSaysUpdating() throws {
        // The state under the retry stays (no flash to another empty state); Retry spins.
        let status = try #require(HomeConnectionStatus.make(linkDown: true, macOnline: true, failed: false, retrying: true, macName: "Studio"))
        #expect(status.kind == .unreachable)
        #expect(status.isRetrying)
        #expect(status.detail == "Updating…")
    }

    @Test func aRetryAfterTheLinkCameBackConnects() throws {
        // Reconnecting clears the dropped link before the read answers.
        let status = try #require(HomeConnectionStatus.make(linkDown: false, macOnline: true, failed: false, retrying: true, macName: "Studio"))
        #expect(status.kind == .connecting)
        #expect(status.empty == nil)
        #expect(HomeConnectionStatus.connectingTitle(macName: "Studio") == "Connecting to Studio…")
    }

    /// Aziz, 2026-12-04: a pull to refresh on a live Home showed "Reconnecting…" over its own wheel.
    /// Its retry adds no toast: a live list shows none while the pull's read is out.
    @Test func aPullOverALiveListAddsNoToast() {
        let pulling = HomeConnectionStatus.make(linkDown: false, macOnline: true, failed: false, retrying: true, macName: "Studio")
        #expect(pulling?.kind == .connecting)
        #expect(HomeToast.make(status: pulling, keptRowsShow: true, pulling: true) == nil)
        // The same retry from anything but a pull (the link came back, arriving at Home) still says so.
        #expect(HomeToast.make(status: pulling, keptRowsShow: true, pulling: false) == .reconnecting)
    }

    /// A pull over a dropped link keeps the toast it had (no swap to "Reconnecting…", no flash).
    @Test func aPullKeepsTheToastItFound() {
        let dropped = HomeConnectionStatus.make(linkDown: true, macOnline: true, failed: false, retrying: false, macName: "Studio")
        let droppedPulling = HomeConnectionStatus.make(linkDown: true, macOnline: true, failed: false, retrying: true, macName: "Studio")
        #expect(HomeToast.make(status: dropped, keptRowsShow: true, pulling: false) == .unreachable)
        #expect(HomeToast.make(status: droppedPulling, keptRowsShow: true, pulling: true) == .unreachable)
        #expect(HomeToast.make(status: droppedPulling, keptRowsShow: true, pulling: false) == .reconnecting)
        let failedPulling = HomeConnectionStatus.make(linkDown: false, macOnline: true, failed: true, retrying: true, macName: "Studio")
        #expect(HomeToast.make(status: failedPulling, keptRowsShow: true, pulling: true) == .refreshFailed)
        let asleepPulling = HomeConnectionStatus.make(linkDown: true, macOnline: false, failed: false, retrying: true, macName: "Studio")
        #expect(HomeToast.make(status: asleepPulling, keptRowsShow: true, pulling: true) == .macOffline)
    }

    /// No kept rows: the empty state says it, never a toast; a live list says nothing.
    @Test func noToastWithoutKeptRowsOrOverALiveList() {
        let dropped = HomeConnectionStatus.make(linkDown: true, macOnline: true, failed: false, retrying: true, macName: "Studio")
        #expect(HomeToast.make(status: dropped, keptRowsShow: false, pulling: false) == nil)
        #expect(HomeToast.make(status: nil, keptRowsShow: true, pulling: true) == nil)
        #expect(HomeToast.make(status: nil, keptRowsShow: true, pulling: false) == nil)
    }
}
