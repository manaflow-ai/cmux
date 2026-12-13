import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileBrowserStream

/// The 2026-10-24 freeze (cmux-next-ios/verify/browser-freeze.md): a shown
/// page whose stream stopped kept its last frame and took touches that went
/// nowhere. The watchdog asks for a keyframe, restarts the decoder, then
/// opens the stream again and says "Reconnecting browser…".
@Suite(.timeLimit(.minutes(2))) struct StallWatchdogTests {
    let t0 = ContinuousClock.now

    func at(_ seconds: Double) -> ContinuousClock.Instant { t0 + .milliseconds(Int(seconds * 1000)) }

    @Test func aStillPageIsProbedThenRestartedThenReopened() {
        var dog = BrowserStallWatchdog()
        dog.start(at: at(0))
        dog.pictureShown(at: at(1))
        #expect(dog.check(at: at(9)) == .none, "a still page sends nothing; that alone is no stall")
        #expect(dog.check(at: at(11)) == .askKeyframe)
        #expect(dog.check(at: at(12)) == .none)
        #expect(dog.check(at: at(14)) == .restartDecoder)
        #expect(dog.check(at: at(15)) == .none, "the decoder restarts once")
        #expect(dog.check(at: at(17)) == .reopen)
        // The model stops it while the stream opens again.
        dog.stop()
        #expect(!dog.watching)
        #expect(dog.check(at: at(30)) == .none)
    }

    @Test func aPictureAnswersTheProbe() {
        var dog = BrowserStallWatchdog()
        dog.start(at: at(0))
        #expect(dog.check(at: at(10)) == .askKeyframe)
        dog.pictureShown(at: at(10.2))
        #expect(dog.check(at: at(14)) == .none)
        #expect(dog.check(at: at(19)) == .none)
        #expect(dog.check(at: at(20.2)) == .askKeyframe, "probed again only after another idle stretch")
    }

    @Test func inputWithNoPictureIsProbedSooner() {
        var dog = BrowserStallWatchdog()
        dog.start(at: at(0))
        dog.pictureShown(at: at(1))
        dog.inputSent(at: at(2))
        #expect(dog.check(at: at(3.5)) == .none)
        #expect(dog.check(at: at(4)) == .askKeyframe)
    }

    @Test func theDecodersOwnRequestIsWatched() {
        var dog = BrowserStallWatchdog()
        dog.start(at: at(0))
        dog.pictureShown(at: at(1))
        dog.keyframeAsked(at: at(2))
        #expect(dog.check(at: at(5)) == .restartDecoder)
        #expect(dog.check(at: at(8)) == .reopen)
    }

    /// Verifier 2, 2026-12-13 (reports/latency-20261211/verify/V3): a still page asked for a
    /// keyframe every 10 s for as long as it was shown, about 350 KB a minute for a page that
    /// was not changing. A host that is heard needs no question.
    @Test func aStillPageWhoseHostIsHeardIsNeverProbed() {
        var dog = BrowserStallWatchdog()
        dog.start(at: at(0))
        dog.pictureShown(at: at(1))
        dog.hostHeard(true, at: at(1))
        for second in stride(from: 2.0, through: 62.0, by: 1.0) {
            #expect(dog.check(at: at(second)) == .none, "second \(second)")
        }
    }

    @Test func aHostGoneSilentOpensTheStreamAgainWithoutAskingIt() {
        var dog = BrowserStallWatchdog()
        dog.start(at: at(0))
        dog.pictureShown(at: at(1))
        dog.hostHeard(true, at: at(1))
        dog.hostHeard(false, at: at(30))
        #expect(dog.check(at: at(33)) == .none, "a short silence is the path, not the stream")
        #expect(dog.check(at: at(36)) == .reopen)
    }

    @Test func aSilenceThatEndsIsForgotten() {
        var dog = BrowserStallWatchdog()
        dog.start(at: at(0))
        dog.hostHeard(true, at: at(0))
        dog.hostHeard(false, at: at(10))
        dog.hostHeard(true, at: at(13))
        #expect(dog.check(at: at(17)) == .none)
        #expect(dog.check(at: at(60)) == .none)
    }

    @Test func inputWithNoPictureIsStillProbedWhenTheHostIsHeard() {
        var dog = BrowserStallWatchdog()
        dog.start(at: at(0))
        dog.pictureShown(at: at(1))
        dog.hostHeard(true, at: at(1))
        dog.inputSent(at: at(20))
        #expect(dog.check(at: at(22)) == .askKeyframe)
        #expect(dog.check(at: at(25)) == .restartDecoder)
        #expect(dog.check(at: at(28)) == .reopen)
    }

    @Test func aHostThatSaysNothingAboutItselfIsProbedAsBefore() {
        var dog = BrowserStallWatchdog()
        dog.start(at: at(0))
        dog.pictureShown(at: at(1))
        #expect(dog.check(at: at(11)) == .askKeyframe)
    }

    @Test func nothingHappensWhileNotWatching() {
        var dog = BrowserStallWatchdog()
        dog.keyframeAsked(at: at(0))
        dog.inputSent(at: at(0))
        #expect(dog.check(at: at(60)) == .none)
    }
}

@MainActor @Suite(.timeLimit(.minutes(2))) struct StallModelTests {
    func settle() async { for _ in 0..<40 { await Task.yield() } }

    func until(_ check: () -> Bool) async {
        for _ in 0..<200 where !check() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// A shown, welcomed page with no ticking watchdog (the test looks itself).
    func shownPage() async throws -> (StreamedBrowserModel, FakeOpener) {
        let opener = FakeOpener()
        let model = StreamedBrowserModel(tab: "s7", url: URL(string: "https://example.com/")) { sink, tab, url in
            try await opener.openBrowser(tab: tab, url: url?.absoluteString, sink: sink)
        }
        model.watchdogTick = { throw CancellationError() }
        model.setVisible(true)
        model.layout(points: CGSize(width: 402, height: 700), screenScale: 3)
        await until { opener.sink("s7") != nil }
        await settle()
        opener.sink("s7")?.browserMessage(Data(#"{"t":"welcome","caps":["input.service"]}"#.utf8))
        await settle()
        return (model, opener)
    }

    @Test func aPageWithNoPictureAfterAKeyframeRequestOpensAgainAndSaysSo() async throws {
        let (model, opener) = try await shownPage()
        let first = try #require(opener.stream("s7"))
        let now = ContinuousClock.now
        model.checkStall(at: now + .seconds(11))
        #expect(first.keyframes == 1, "a still page is probed with a keyframe request")
        model.checkStall(at: now + .seconds(15))
        #expect(first.keyframes == 2, "unanswered: the decoder restarts and asks again")
        model.checkStall(at: now + .seconds(18))
        await until { opener.tabs.count == 2 }
        #expect(first.isClosed)
        #expect(opener.tabs == ["s7", "s7"])
        #expect(model.phase == .waiting(StreamedBrowserModel.reconnectingText))
    }

    @Test func aStreamTheLibraryEndedAsStalledReconnects() async throws {
        let (model, opener) = try await shownPage()
        opener.sink("s7")?.browserClosed(code: "stalled", reason: "the page stopped answering input")
        await until { opener.tabs.count == 2 }
        #expect(opener.tabs == ["s7", "s7"])
        #expect(model.phase == .waiting(StreamedBrowserModel.reconnectingText))
    }

    @Test func aPageThatKeepsStallingStopsAndOffersReopen() async throws {
        let (model, opener) = try await shownPage()
        for round in 1...StreamedBrowserModel.maxStallReconnects {
            opener.sink("s7")?.browserClosed(code: "stalled", reason: "")
            await until { opener.tabs.count == round + 1 }
            #expect(model.phase == .waiting(StreamedBrowserModel.reconnectingText))
            await settle()
            opener.sink("s7")?.browserMessage(Data(#"{"t":"welcome","caps":["input.service"]}"#.utf8))
            await settle()
        }
        opener.sink("s7")?.browserClosed(code: "stalled", reason: "")
        await settle()
        #expect(opener.tabs.count == StreamedBrowserModel.maxStallReconnects + 1, "no endless cycle")
        #expect(model.canReopen)
        model.reopen()
        await until { opener.tabs.count == StreamedBrowserModel.maxStallReconnects + 2 }
        #expect(opener.tabs.count == StreamedBrowserModel.maxStallReconnects + 2)
    }

    /// One decoded picture reaches the model, as the decoder reports it.
    func picture(_ model: StreamedBrowserModel) async {
        let frames = model.meter.frames
        model.decoder.shown(.init(frame: 1, latencyMicros: nil, decodeMicros: 900, bytes: 4_000, width: 804, height: 1_328))
        await until { model.meter.frames > frames }
    }

    /// The rig's 2026-12-13 freeze (reports/latency-20261211/verify/T3/FINDING-mirror-frozen-after-20s-stalls.txt):
    /// the Mac was unreachable for 20 s four times, 12 s apart. Each time the stream opened again
    /// and drew; the fourth time the page gave up for good ("This page stopped responding."),
    /// because a reconnect was forgiven only after 20 s of picture. A reconnect that brought the
    /// picture back worked: it is the link that stalled, not the page.
    @Test func aPageWhoseReconnectsBringThePictureBackKeepsReconnecting() async throws {
        let (model, opener) = try await shownPage()
        await picture(model)
        let rounds = StreamedBrowserModel.maxStallReconnects + 3
        for round in 1...rounds {
            opener.sink("s7")?.browserClosed(code: "stalled", reason: "")
            await until { opener.tabs.count == round + 1 }
            try #require(opener.tabs.count == round + 1, "stall \(round) opens the stream again")
            #expect(model.phase == .waiting(StreamedBrowserModel.reconnectingText))
            #expect(!model.canReopen)
            await settle()
            opener.sink("s7")?.browserMessage(Data(#"{"t":"welcome","caps":["input.service"]}"#.utf8))
            await settle()
            await picture(model)
            #expect(model.phase == .live)
        }
    }

    /// The watchdog's own reopen (no picture 16 s after the last one) is the same reconnect.
    @Test func theWatchdogsReopenIsForgivenByThePictureItBrings() async throws {
        let (model, opener) = try await shownPage()
        await picture(model)
        var now = ContinuousClock.now
        let rounds = StreamedBrowserModel.maxStallReconnects + 2
        for round in 1...rounds {
            model.checkStall(at: now + .seconds(11))
            model.checkStall(at: now + .seconds(15))
            model.checkStall(at: now + .seconds(18))
            await until { opener.tabs.count == round + 1 }
            try #require(opener.tabs.count == round + 1, "stall \(round) opens the stream again")
            await settle()
            opener.sink("s7")?.browserMessage(Data(#"{"t":"welcome","caps":["input.service"]}"#.utf8))
            await settle()
            await picture(model)
            #expect(model.phase == .live)
            now = ContinuousClock.now
        }
    }

    /// A browser host that draws once and exits each time it is started (`eof` with the link
    /// up) is not a link stall: its picture does not forgive the count, so it stops.
    @Test func aHostThatDrawsOnceAndExitsEachTimeStillStops() async throws {
        let (model, opener) = try await shownPage()
        await picture(model)
        for round in 1...StreamedBrowserModel.maxStallReconnects {
            opener.sink("s7")?.browserClosed(code: "eof", reason: "")
            await until { opener.tabs.count == round + 1 }
            await settle()
            opener.sink("s7")?.browserMessage(Data(#"{"t":"welcome","caps":["input.service"]}"#.utf8))
            await settle()
            await picture(model)
        }
        opener.sink("s7")?.browserClosed(code: "eof", reason: "")
        await settle()
        #expect(opener.tabs.count == StreamedBrowserModel.maxStallReconnects + 1, "no endless cycle of hosts")
        #expect(model.canReopen)
    }

    func heard(_ live: Bool, _ opener: FakeOpener) async {
        opener.sink("s7")?.browserMessage(Data(#"{"t":"host.heard","live":\#(live)}"#.utf8))
        await settle()
    }

    @Test func aStillPageWithALiveHostAsksNothingForAMinute() async throws {
        let (model, opener) = try await shownPage()
        await picture(model)
        await heard(true, opener)
        let stream = try #require(opener.stream("s7"))
        let now = ContinuousClock.now
        for second in 1...60 { model.checkStall(at: now + .seconds(second)) }
        await settle()
        #expect(stream.keyframes == 0)
        #expect(opener.tabs == ["s7"])
        #expect(model.phase == .live)
    }

    /// The Mac stopped talking under a link that stayed (2026-12-13): the page says so and opens
    /// again; its picture brings it back.
    @Test func aPageWhoseHostWentSilentReconnectsAndComesBack() async throws {
        let (model, opener) = try await shownPage()
        await picture(model)
        await heard(true, opener)
        let first = try #require(opener.stream("s7"))
        await heard(false, opener)
        let now = ContinuousClock.now
        model.checkStall(at: now + .seconds(3))
        #expect(model.phase == .live)
        model.checkStall(at: now + .seconds(7))
        await until { opener.tabs.count == 2 }
        #expect(first.isClosed)
        #expect(first.keyframes == 0, "a silent host is not asked for a keyframe")
        #expect(model.phase == .waiting(StreamedBrowserModel.reconnectingText))
        await settle()
        opener.sink("s7")?.browserMessage(Data(#"{"t":"welcome","caps":["input.service"]}"#.utf8))
        await settle()
        await picture(model)
        #expect(model.phase == .live)
    }

    /// A new stream knows nothing of the last one's host until it is told.
    @Test func aReopenedStreamForgetsTheLastOnesSilence() async throws {
        let (model, opener) = try await shownPage()
        await picture(model)
        await heard(true, opener)
        await heard(false, opener)
        model.checkStall(at: ContinuousClock.now + .seconds(7))
        await until { opener.tabs.count == 2 }
        await settle()
        opener.sink("s7")?.browserMessage(Data(#"{"t":"welcome","caps":["input.service"]}"#.utf8))
        await settle()
        await picture(model)
        model.checkStall(at: ContinuousClock.now + .seconds(8))
        await settle()
        #expect(opener.tabs.count == 2, "the old stream's silence does not reopen the new one")
    }

    /// A stream that ended shows no rate: the overlay's last second of numbers is not a live one.
    @Test func aPageThatGaveUpShowsNoFrameRate() async throws {
        let (model, opener) = try await shownPage()
        await picture(model)
        #expect(model.meter.fps == 1)
        for round in 1...StreamedBrowserModel.maxStallReconnects {
            opener.sink("s7")?.browserClosed(code: "stalled", reason: "")
            await until { opener.tabs.count == round + 1 }
            #expect(model.meter.fps == 0, "a stream being opened again draws nothing")
            await settle()
            opener.sink("s7")?.browserMessage(Data(#"{"t":"welcome","caps":["input.service"]}"#.utf8))
            await settle()
        }
        opener.sink("s7")?.browserClosed(code: "stalled", reason: "")
        await settle()
        #expect(model.canReopen)
        #expect(model.meter.fps == 0)
        #expect(model.meter.kbps == 0)
        #expect(model.meter.width == 804, "the picture's size stays: the held frame is still that size")
    }

    /// The rig's 05:02:31 hang: the Mac's browser host crashed, hostd ended
    /// the stream (`eof`) while the link stayed up, and the shown page waited
    /// for a new link that never came ("Reconnecting to the Mac…" for good).
    @Test func aShownPageWhoseMacStreamEndedOpensAgain() async throws {
        let (model, opener) = try await shownPage()
        opener.sink("s7")?.browserClosed(code: "eof", reason: "")
        await until { opener.tabs.count == 2 }
        #expect(opener.tabs == ["s7", "s7"])
        #expect(model.phase == .waiting(StreamedBrowserModel.reconnectingText))
        #expect(StreamedBrowserModel.afterClose(code: "eof", shown: false, autoReopens: 0) == .waitForView)
        #expect(StreamedBrowserModel.afterClose(code: "link_closed", shown: true, autoReopens: 0) == .waitForLink)
    }

    @Test func aHiddenStalledPageWaitsUntilShown() {
        #expect(StreamedBrowserModel.afterClose(code: "stalled", shown: false, autoReopens: 0) == .waitForView)
        #expect(StreamedBrowserModel.afterClose(code: "stalled", shown: true, autoReopens: 5) == .reconnect)
    }
}
