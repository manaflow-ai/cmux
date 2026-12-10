import CmuxNextCloud
import Testing

/// Where a Cloud v2 chat's new machine terminal or browser lands: beside the chat from the chat, and in the pane (or
/// a split of it) of the machine terminal or machine browser the person pressed the key in. User, 2026-12-05: Cmd-D
/// and Cmd-Shift-D from a Cloud terminal split it, and Cmd-Shift-L from a Cloud browser, terminal or chat makes
/// another Cloud browser.
@MainActor
struct CloudToolPlaceTests {
    final class Pane {}

    /// Focused chat, machine terminal or machine browser (the last two are one case: a tab the chat opened) by each
    /// command: new tab (Ctrl-`, Cmd-T's pick, Cmd-Shift-L), Split Right (Cmd-D), Split Down (Cmd-Shift-D).
    @Test func eachCommandFromEachFocusedTab() {
        #expect(CloudToolPlace.resolve(fromChat: true, splitDown: nil) == .besideChat)
        #expect(CloudToolPlace.resolve(fromChat: true, splitDown: false) == .besideChat)
        #expect(CloudToolPlace.resolve(fromChat: true, splitDown: true) == .besideChat)
        #expect(CloudToolPlace.resolve(fromChat: false, splitDown: nil) == .tab)
        #expect(CloudToolPlace.resolve(fromChat: false, splitDown: false) == .split(down: false))
        #expect(CloudToolPlace.resolve(fromChat: false, splitDown: true) == .split(down: true))
        #expect(CloudToolPlace.besideChat.splitsDown == nil && CloudToolPlace.tab.splitsDown == nil)
        #expect(CloudToolPlace.split(down: true).splitsDown == true && CloudToolPlace.split(down: false).splitsDown == false)
    }

    /// A kept place is handed out once, to the chat and kind it was asked for.
    @Test func aPlaceIsTakenOnceByItsChatAndKind() {
        let places = CloudToolPlaces<Pane>(), pane = Pane()
        var landed = 0
        places.expect(.split(down: true), in: pane, chat: "chat-1", browser: false) { landed += 1 }
        #expect(places.take(chat: "chat-1", browser: true) == nil)
        #expect(places.take(chat: "chat-2", browser: false) == nil)
        let held = places.take(chat: "chat-1", browser: false)
        #expect(held?.pane === pane && held?.place == .split(down: true))
        held?.landed?()
        #expect(landed == 1)
        #expect(places.take(chat: "chat-1", browser: false) == nil)
    }

    /// Beside the chat keeps nothing and clears an older ask; a forgotten, stale or closed-pane place is none.
    @Test func noPlaceForBesideChatForgottenStaleOrClosed() {
        var time = ContinuousClock.now
        let places = CloudToolPlaces<Pane>(now: { time }), pane = Pane()
        places.expect(.tab, in: pane, chat: "c", browser: true)
        places.expect(.besideChat, in: pane, chat: "c", browser: true)
        #expect(places.take(chat: "c", browser: true) == nil)

        places.expect(.tab, in: pane, chat: "c", browser: true)
        places.forget(chat: "c", browser: true)
        #expect(places.take(chat: "c", browser: true) == nil)

        places.expect(.tab, in: pane, chat: "c", browser: false)
        time = time + CloudToolPlaces<Pane>.life + .seconds(1)
        #expect(places.take(chat: "c", browser: false) == nil)

        var closing: Pane? = Pane()
        places.expect(.tab, in: closing!, chat: "c", browser: false)
        closing = nil
        #expect(places.take(chat: "c", browser: false) == nil)

        // A newer ask replaces the older one.
        places.expect(.tab, in: pane, chat: "c", browser: false)
        places.expect(.split(down: false), in: pane, chat: "c", browser: false)
        #expect(places.take(chat: "c", browser: false)?.place == .split(down: false))
    }
}
