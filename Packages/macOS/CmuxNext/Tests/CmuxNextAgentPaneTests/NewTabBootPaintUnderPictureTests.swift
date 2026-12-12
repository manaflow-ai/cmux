import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextPages

/// Aziz 2026-12-07, a Cmd-T with no loaded page to adopt. Once a complete picture of the New Tab page stands under the
/// new page (the kept picture, found and drawn under the address row), the page's prerendered boot frame must not take
/// its place: that frame is an empty composer box, with no chips, no controls and no chat list (8 refreshes of the
/// 22:25 film, between the empty page and the complete one). With a picture under it the pane read: complete picture,
/// empty box, complete page.
///
/// Three things ended at the boot paint, each started by `AgentTabContent.drawLastPage` once a picture is on the pane:
/// the hold that keeps a Chromium page outside the window (`holdChromiumPageUntilPainted`, `bootReveals`), the wait the
/// picture is cleared at (`clearPictureWhenShown` over `whenPageShown`), and the page's loading state, whose leaving
/// clears the picture too (`loadingView.whenRevealed`: the road of a WebKit page, which has no hold).
///
/// The rule (`AgentPaneBootPaint`): a picture that stands before the boot frame showed covers it. The boot paint is
/// still recorded and still ends the waits that only ask whether the page drew (a pane's paint hold); the three above
/// end at the page's own paint, or as the picture goes first, and then as they did with no picture.
///
/// The page is the test's and reports nothing by itself. The calls are the ones `drawLastPage` makes, in its order,
/// and the two paints are the page's own messages.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct NewTabBootPaintUnderPictureTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private func newTabModel() -> AgentPaneModel {
        AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
    }

    /// The page's prerendered boot frame painted: the empty composer box.
    private func bootPaint(_ model: AgentPaneModel) async {
        _ = await model.respond(to: AgentPaneRequest(body: [
            "method": "pane.painted",
            "params": ["newTabDrawn": true, "boot": true],
        ]))
    }

    /// The page's own app drew: the complete page.
    private func wholePaint(_ model: AgentPaneModel) async {
        _ = await model.respond(to: AgentPaneRequest(body: [
            "method": "pane.painted",
            "params": ["newTabDrawn": true],
        ]))
    }

    // MARK: The model's waits (no window)

    @Test func aBootPaintUnderAPictureEndsOnlyTheWaitsThatDoNotShowThePage() async throws {
        let model = newTabModel()
        var order: [String] = []
        model.pictureCovers(true)
        model.whenBootShowsOrPainted { order.append("shows-1") }
        model.whenBootOrPainted { order.append("drew") }
        model.whenBootShowsOrPainted { order.append("shows-2") }

        await bootPaint(model)
        #expect(model.hasBootPainted, "the boot paint is recorded under a picture too")
        #expect(!model.hasPainted)
        #expect(order == ["drew"], "under a complete picture the boot paint ended a wait that puts the page on screen")
        // Asked after it, under the picture still: it waits, and a wait that only asks whether the page drew does not.
        model.whenBootShowsOrPainted { order.append("shows-3") }
        model.whenBootOrPainted { order.append("drew-late") }
        #expect(order == ["drew", "drew-late"])

        await wholePaint(model)
        #expect(model.hasPainted)
        #expect(order == ["drew", "drew-late", "shows-1", "shows-2", "shows-3"], "the page's own paint ends every wait, in the order asked")
        model.pictureCovers(false)
        #expect(order.count == 5, "the picture going after the page painted ran a wait again")
    }

    @Test func withNoPictureTheBootPaintEndsEveryWaitInTheOrderAsked() async throws {
        let model = newTabModel()
        var order: [String] = []
        model.whenBootShowsOrPainted { order.append("shows-1") }
        model.whenBootOrPainted { order.append("drew") }
        model.whenBootShowsOrPainted { order.append("shows-2") }
        await bootPaint(model)
        #expect(order == ["shows-1", "drew", "shows-2"], "with no picture the boot frame shows as before, in one list's order")
        var now = false
        model.whenBootShowsOrPainted { now = true }
        #expect(now, "a boot frame that shows did not answer at once")
        await wholePaint(model)
        #expect(order.count == 3, "the page's paint ran a boot wait a second time")
    }

    @Test func aPictureThatWentBeforeTheBootPaintLeavesItAsItWas() async throws {
        let model = newTabModel()
        var shows = 0
        model.pictureCovers(true)
        model.whenBootShowsOrPainted { shows += 1 }
        model.pictureCovers(false)
        #expect(shows == 0, "a picture going before any paint showed a page that drew nothing")
        await bootPaint(model)
        #expect(shows == 1, "the boot frame did not show at its paint once the picture had gone")
    }

    @Test func aBootFrameThatPaintedUnderAPictureShowsAsThePictureGoes() async throws {
        let model = newTabModel()
        var shows = 0
        model.pictureCovers(true)
        model.whenBootShowsOrPainted { shows += 1 }
        await bootPaint(model)
        #expect(shows == 0)
        model.pictureCovers(false)
        #expect(shows == 1, "the picture went and the boot frame under it did not show in that turn")
        model.pictureCovers(false)
        await wholePaint(model)
        #expect(shows == 1, "a wait ran twice")
    }

    @Test func aPictureThatComesAfterTheBootFrameShowedCoversNothing() async throws {
        let model = newTabModel()
        await bootPaint(model)
        model.pictureCovers(true)
        var now = false
        model.whenBootShowsOrPainted { now = true }
        #expect(now, "a picture put under a boot frame already on screen held the page's waits")
    }

    /// A wait can end a pane's hold, whose layout clears the picture, which comes back into the boot paint
    /// (`pictureBelowWent()`), and waits read `hasBootPainted`: neither may overlap the access that runs them.
    @Test func aWaitMayClearThePictureAndReadTheBootPaintFromInside() async throws {
        let model = newTabModel()
        var order: [String] = []
        model.pictureCovers(true)
        model.whenBootShowsOrPainted { order.append(model.hasBootPainted ? "shows" : "shows-unpainted") }
        model.whenBootOrPainted {
            order.append(model.hasBootPainted ? "drew" : "drew-unpainted")
            model.pictureCovers(false)
            order.append("picture-went")
        }
        await bootPaint(model)
        #expect(order == ["drew", "shows", "picture-went"], "the picture going from inside a wait did not show the boot frame in that turn")
    }

    /// A chat under its picture (a relaunch's last frame) has no boot frame: its waits end at its paint, as before.
    @Test func aChatUnderItsPictureEndsItsWaitsAtItsPaint() async throws {
        let model = AgentPaneModel(host: NoHost(), sessionId: "relaunched-chat")
        var shows = 0
        model.pictureCovers(true)
        model.whenBootShowsOrPainted { shows += 1 }
        model.pictureCovers(false)
        model.pictureCovers(true)
        #expect(shows == 0)
        model.markPainted()
        #expect(shows == 1, "a chat's paint under its picture did not end its loading state's wait")
    }

    // MARK: The loading state (a WebKit page: it waits in place, clear, and has no hold)

    @Test func theLoadingStateOfAPageUnderAPictureStaysThroughTheBootPaint() async throws {
        let model = newTabModel()
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: false, testRoot: true))
        defer { view.close() }
        try #require(view.loadingView.superview === view, "fixture: the page has no loading state to end")
        var revealed = false
        view.standOverPicture()
        view.loadingView.whenRevealed { revealed = true }

        await bootPaint(model)
        #expect(view.loadingView.superview === view, "the boot paint ended the loading state of a page under a complete picture")
        #expect(view.pageContent.alphaValue == 0, "the boot frame shows over the picture")
        #expect(!revealed, "the boot paint took the road that clears the picture")

        await wholePaint(model)
        #expect(view.loadingView.superview == nil, "the page painted and its loading state stayed")
        #expect(view.pageContent.alphaValue == 1)
        #expect(revealed)
    }

    @Test func theLoadingStateEndsAtTheBootPaintWithNoPictureAndAsAPictureGoes() async throws {
        let file = try #require(AgentPageTestRoot.page)
        // No picture: as before.
        let bare = newTabModel()
        let bareView = try #require(AgentPaneView(model: bare, source: .bundled(file), pageHost: false, testRoot: true))
        defer { bareView.close() }
        await bootPaint(bare)
        #expect(bareView.loadingView.superview == nil, "with no picture the boot paint no longer ends the loading state")
        #expect(bareView.pageContent.alphaValue == 1)

        // The picture goes while the boot frame waits under it (a resize drops it, its pane shows another tab).
        let model = newTabModel()
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: false, testRoot: true))
        defer { view.close() }
        view.standOverPicture()
        await bootPaint(model)
        try #require(view.loadingView.superview === view)
        view.pictureBelowWent()
        #expect(view.loadingView.superview == nil, "the picture went and the boot frame under it did not show")
        #expect(view.pageContent.alphaValue == 1)
    }

    // MARK: The page in a window, as `drawLastPage` leaves it (spare-pool's case, in Chromium and in WebKit)

    /// A New Tab page that has not painted, in a window: in Chromium, or in WebKit (its window is ordered front; whether
    /// WebKit draws frames in it is the Mac's: with no display routed to the test it draws none).
    private func newTabPage(chromium: Bool) async throws -> (AgentPaneView, NSWindow) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting: FakeChromiumHosting? = chromium ? FakeChromiumHosting() : nil
        let view = try #require(AgentPaneView(model: newTabModel(), source: .bundled(file), pageHost: true, testRoot: true, chromium: hosting))
        if let page = view.page { await page.chromiumStart?.value }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: chromium ? .titled : .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        window.contentView = view
        if !chromium { window.orderFrontRegardless() }
        view.layoutSubtreeIfNeeded()
        try #require(view.page != nil && view.pageDrawsOverCovers == chromium, "fixture: the page does not show in \(chromium ? "Chromium" : "WebKit")")
        return (view, window)
    }

    private func waitUntil(_ limit: Duration, _ done: () -> Bool) async throws {
        let clock = ContinuousClock()
        let end = clock.now + limit
        while !done(), clock.now < end { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// Whether the page drew `count` frames, one after the other, within `limit`.
    private func drew(_ count: Int, framesOf view: AgentPaneView, within limit: Duration) async throws -> Bool {
        let clock = ContinuousClock()
        let end = clock.now + limit
        for _ in 0..<count {
            var drawn = false
            view.page?.afterNextFrame { drawn = true }
            while !drawn, clock.now < end { try await Task.sleep(for: .milliseconds(5)) }
            guard drawn else { return false }
        }
        return true
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aBootPaintUnderACompletePictureShowsNothingUntilThePageHasPainted(chromium: Bool) async throws {
        let (view, window) = try await newTabPage(chromium: chromium)
        defer { view.page?.close(); window.close() }
        let model = view.model
        try #require(!model.hasPainted && !model.hasBootPainted, "fixture: the page painted before its picture stood")

        // The picture's own bound: the longest it stays once the page may show, when no frame of the page reaches the
        // window sooner. A WebKit page draws a frame (an animation frame, then a presentation update) only in a window a
        // display shows; on a test Mac with no display routed it draws none, and its picture goes at this bound. So the
        // bound is short there. Its clock starts when the page may show, never before: with it the arm proves the same
        // order, frames or none. That frames in place take the picture is `AgentPanePageShownTests`'.
        let bound: Duration = chromium ? .seconds(30) : .seconds(1)
        // Past the WebKit page's bound: a boot paint that had started the picture's clock would have taken it by then.
        let quiet: Duration = chromium ? .milliseconds(400) : .milliseconds(1500)

        // What `AgentTabContent.drawLastPage` does once a kept picture is on the pane, in its order. The picture is a
        // flag here: clearing it is the pane's `clearLaunchImage`, which tells the page (`onLaunchImageCleared`).
        var gone = false
        var paintedWhenItWent: Bool?
        view.standOverPicture()
        view.holdChromiumPageUntilPainted()
        let mayClear = view.clearPictureWhenShown(limit: bound) { [weak view] in
            guard !gone, let view else { return }
            gone = true
            paintedWhenItWent = view.model.hasPainted
            view.pictureBelowWent()
        }
        view.layoutSubtreeIfNeeded()
        // A Chromium page draws over every cover, so it lies outside the window; a WebKit page waits in place, clear.
        try #require(view.holdsPageAway == chromium, "fixture: the page is \(view.holdsPageAway ? "" : "not ")held outside the window")

        await bootPaint(model)
        try #require(model.hasBootPainted && !model.hasPainted, "fixture: the boot paint was not taken as one")
        if chromium {
            #expect(view.holdsPageAway, "the boot paint brought the page back into the window, over its complete picture")
        } else {
            #expect(view.pageContent.alphaValue == 0, "the boot paint showed the WebKit page over its complete picture")
        }
        #expect(!mayClear(), "the picture's own limit may take it before the page showed")
        // The frames after it: the picture stands. A Chromium page draws while it is held away; a WebKit page that
        // stays clear under its loading state may draw none, so there the time alone is the proof.
        if chromium {
            let flowed = try await drew(4, framesOf: view, within: .seconds(10))
            try #require(flowed, "fixture: the page drew no frames here, so nothing was proved")
        }
        try await waitUntil(quiet) { gone }
        #expect(!gone, "the picture went at the boot paint, before the page painted: complete picture, empty box, complete page")
        if chromium {
            #expect(view.holdsPageAway, "the page came back into the window before it painted")
        }

        await wholePaint(model)
        try #require(model.hasPainted, "fixture: the paint was not taken as one")
        #expect(!view.holdsPageAway, "the page is not back in the window in the turn it painted")
        try await waitUntil(.seconds(10)) { gone }
        #expect(gone, "the picture stayed after the page painted and its frames reached the window, or past its bound")
        #expect(paintedWhenItWent == true, "the picture went before the page painted")
    }

    /// The picture goes first (a resize drops old-size pixels, the pane shows another tab): the boot frame shows as it
    /// does with no picture, in the turn the picture went if it painted under it, at its paint if it had not.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func whenThePictureGoesFirstTheBootFrameShowsAsBefore(bootPaintedUnderIt: Bool) async throws {
        let (view, window) = try await newTabPage(chromium: true)
        defer { view.page?.close(); window.close() }
        let model = view.model
        view.standOverPicture()
        view.holdChromiumPageUntilPainted()
        view.layoutSubtreeIfNeeded()
        try #require(view.holdsPageAway, "fixture: the page is not held outside the window")

        if bootPaintedUnderIt {
            await bootPaint(model)
            try #require(view.holdsPageAway, "fixture: the boot paint brought the page back under its picture")
            view.pictureBelowWent()
            #expect(!view.holdsPageAway, "the picture went and the page with its boot frame stayed outside the window")
        } else {
            view.pictureBelowWent()
            #expect(view.holdsPageAway, "a page that drew nothing came into the window as its picture went")
            await bootPaint(model)
            #expect(!view.holdsPageAway, "the boot paint did not bring the page back once its picture had gone")
        }
        #expect(view.loadingView.superview == nil, "the boot frame shows and the loading state stayed")
        #expect(!model.hasPainted)
    }
}
