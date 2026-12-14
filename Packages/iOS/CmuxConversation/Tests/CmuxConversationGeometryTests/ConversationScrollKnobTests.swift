import CmuxConversationGeometry
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing

/// The transcript's scroll indicator shows the reader's place in the whole conversation the
/// phone knows, not in the window of rows held (`ConversationScrollKnobModel`): it may change
/// only when the reader scrolls, and when the conversation grows (a page nobody had before, a
/// new message). A trim of the window's far side and a page of known messages coming back
/// change nothing in it.
@Suite struct ConversationScrollKnobTests {
    typealias Model = ConversationScrollKnobModel
    typealias Window = ConversationScrollKnobWindow

    static let screen: CGFloat = 700
    static let track: CGFloat = 640

    /// A message's height: a function of its number, 30 to 329 pt, so no two stretches weigh
    /// the same.
    static func height(_ seq: Int) -> CGFloat { CGFloat(30 + (seq &* 7919) % 300) }

    /// The rows for messages `seqs`, `tail` of content under the newest.
    static func window(_ seqs: ClosedRange<Int>, start: Int = 1, newest: Int, tail: CGFloat = 0,
                       height: (Int) -> CGFloat = ConversationScrollKnobTests.height) -> Window {
        var ends: [CGFloat] = []
        var y: CGFloat = 0
        for seq in seqs {
            y += height(seq)
            ends.append(y)
        }
        return Window(seqs: Array(seqs), ends: ends, start: 0, contentHeight: y + tail,
                      holdsStart: seqs.lowerBound == start, holdsNewest: seqs.upperBound == newest)
    }

    /// The content's `y` of the top of message `seq` in `window`.
    static func top(of seq: Int, in window: Window) -> CGFloat {
        guard let index = window.seqs.firstIndex(of: seq) else { return 0 }
        return index == 0 ? window.start : window.ends[index - 1]
    }

    /// The bar for a screen whose top edge is `into` points into message `seq`.
    static func bar(_ model: Model, at seq: Int, into: CGFloat = 0) -> (top: CGFloat, length: CGFloat) {
        let y = top(of: seq, in: model.window) + into
        return model.geometry(top: y, bottom: y + screen, track: track).bar
    }

    // MARK: The bar

    /// The system's own bar, as measured on an iPhone 17 Pro for a conversation about ten screens
    /// long (content 9,049.26 pt in a scroll view 874 pt tall, 224 pt of it under the header and
    /// 142.04 pt under the composer, on a track 518.67 pt long): 47.67 pt long, and its top at
    /// 227, 279.33, 331.67, 384 and 692 pt for the offsets below. The length counts the room
    /// under the bars in the screen and in the content alike.
    @Test func theBarIsAsLongAsTheSystemsForAShortConversation() {
        let content: CGFloat = 9049.2552, bounds: CGFloat = 874, above: CGFloat = 224, below: CGFloat = 142.0433
        let track: CGFloat = 518.6667, trackTop: CGFloat = 224
        let measured: [(offset: CGFloat, top: CGFloat)] = [(-224, 227), (737.3333, 279.3333), (1698.6667, 331.6667), (2660, 384), (8317.3333, 692)]
        for stop in measured {
            let top = stop.offset + above
            let bottom = stop.offset + bounds - below
            let geometry = ConversationScrollKnobGeometry(
                before: top, after: content - bottom, visible: bottom - top, all: content, track: track, margin: above + below
            )
            // The system draws on whole pixels: a third of a point here.
            #expect(abs(geometry.bar.length - 47.6667) < 0.34, "length \(geometry.bar.length) at \(stop.offset)")
            #expect(abs(trackTop + geometry.bar.top - stop.top) < 0.34, "top \(trackTop + geometry.bar.top) at \(stop.offset)")
        }
        // Without the room under the bars the bar would be at its shortest: 29 pt asked for.
        #expect(ConversationScrollKnobGeometry(before: 0, after: 8541, visible: 507.96, all: content, track: track).bar.length == 36)
    }

    @Test func theBarRunsFromOneEndOfItsTrackToTheOther() {
        var geometry = ConversationScrollKnobGeometry(before: 0, after: 9300, visible: 700, all: 10000, track: 640)
        #expect(geometry.scrolls)
        #expect(geometry.bar.top == 3)
        #expect(abs(geometry.bar.length - 634 * 0.07) < 0.001)
        geometry.before = 9300
        geometry.after = 0
        #expect(abs(geometry.bar.top + geometry.bar.length - 637) < 0.001)
        geometry.before = 4650
        geometry.after = 4650
        #expect(abs(geometry.bar.top - (3 + geometry.travel / 2)) < 0.001)
        #expect(abs(geometry.place(barTop: geometry.bar.top) - 0.5) < 0.0001)
    }

    @Test func aLongConversationsBarIsNeverShorterThanTheSystems() {
        let geometry = ConversationScrollKnobGeometry(before: 500_000, after: 1_000_000, visible: 700, all: 1_500_700, track: 640)
        #expect(geometry.bar.length == 36)
        #expect(abs(geometry.bar.top - (3 + (640 - 6 - 36) / 3)) < 0.001)
    }

    @Test func contentPulledPastAnEndSqueezesTheBarAgainstIt() {
        var geometry = ConversationScrollKnobGeometry(before: 0, after: 9300, visible: 700, all: 10000, track: 640, over: -20)
        #expect(geometry.bar.top == 3)
        #expect(abs(geometry.bar.length - (634 * 0.07 - 20)) < 0.001)
        geometry.over = -400
        #expect(geometry.bar.length == 8)
        geometry = ConversationScrollKnobGeometry(before: 9300, after: 0, visible: 700, all: 10000, track: 640, over: 20)
        #expect(abs(geometry.bar.top + geometry.bar.length - 637) < 0.001)
        #expect(abs(geometry.bar.length - (634 * 0.07 - 20)) < 0.001)
    }

    @Test func aConversationThatFitsTheScreenHasNoBar() {
        #expect(!ConversationScrollKnobGeometry(before: 0, after: 0, visible: 700, all: 500, track: 640).scrolls)
        #expect(!ConversationScrollKnobGeometry(before: 10, after: 900, visible: 700, all: 1610, track: 40).scrolls)
    }

    // MARK: A conversation held whole

    /// With every message held, the indicator is the system's own: the place in the content.
    @Test func aConversationHeldWholeShowsTheSystemsPlace() {
        var ours = Model(kind: .anchored), system = Model(kind: .held)
        let whole = Self.window(1...400, newest: 400, tail: 24)
        ours.sync(whole)
        system.sync(whole)
        for y in stride(from: CGFloat(-80), through: whole.contentHeight - Self.screen + 80, by: 131) {
            let a = ours.geometry(top: y, bottom: y + Self.screen, track: Self.track).bar
            let b = system.geometry(top: y, bottom: y + Self.screen, track: Self.track).bar
            #expect(abs(a.top - b.top) < 0.001, "top at \(y): \(a.top) and the system's \(b.top)")
            #expect(abs(a.length - b.length) < 0.001, "length at \(y): \(a.length) and the system's \(b.length)")
        }
    }

    // MARK: The window moves, the indicator does not

    @Test func lettingTheOlderSideGoChangesNothing() {
        var model = Model()
        model.sync(Self.window(1...1800, newest: 1800))
        let before = Self.bar(model, at: 1500, into: 12.5)
        model.sync(Self.window(201...1800, newest: 1800))
        let after = Self.bar(model, at: 1500, into: 12.5)
        #expect(abs(after.top - before.top) < 0.0001)
        #expect(abs(after.length - before.length) < 0.0001)
        // The system's indicator, over the rows held, moved.
        var system = Model(kind: .held)
        system.sync(Self.window(1...1800, newest: 1800))
        let was = Self.bar(system, at: 1500, into: 12.5)
        system.sync(Self.window(201...1800, newest: 1800))
        #expect(abs(Self.bar(system, at: 1500, into: 12.5).top - was.top) > 5)
    }

    @Test func lettingTheNewerSideGoChangesNothing() {
        var model = Model()
        model.sync(Self.window(1...1800, newest: 1800, tail: 30))
        let before = Self.bar(model, at: 300, into: 4)
        model.sync(Self.window(1...1400, newest: 1800))
        let after = Self.bar(model, at: 300, into: 4)
        #expect(abs(after.top - before.top) < 0.0001)
        #expect(abs(after.length - before.length) < 0.0001)
    }

    @Test func aPageOfKnownMessagesComingBackChangesNothing() {
        var model = Model()
        model.sync(Self.window(1001...2600, newest: 2600))
        // Up a page nobody had (the conversation grows), then the newer side goes.
        model.sync(Self.window(951...2600, newest: 2600))
        model.sync(Self.window(951...2350, newest: 2600))
        let far = Self.bar(model, at: 1000, into: 7)
        // Back down: a page from the phone's history, and the older side goes.
        model.sync(Self.window(951...2400, newest: 2600))
        #expect(abs(Self.bar(model, at: 1000, into: 7).top - far.top) < 0.0001)
        model.sync(Self.window(1101...2400, newest: 2600))
        let near = Self.bar(model, at: 2000, into: 7)
        // And up again: the page that left comes back from the server.
        model.sync(Self.window(1051...2400, newest: 2600))
        let again = Self.bar(model, at: 2000, into: 7)
        #expect(abs(again.top - near.top) < 0.0001)
        #expect(abs(again.length - near.length) < 0.0001)
    }

    /// A reader goes up 10,000 messages of a 20,000 message conversation and back, the window
    /// trimmed on the way as the store does: wherever they stand, the bar is where it was the
    /// last time they stood there, and it never runs against the scroll.
    @Test func tenThousandMessagesUpAndBackTheBarIsWhereItWas() {
        var model = Model()
        var low = 19_951, high = 20_000
        model.sync(Self.window(low...high, newest: 20_000))
        var last = Self.bar(model, at: low).top
        while low > 10_000 {
            // The page lands: the conversation the phone knows grows, and the bar may move.
            low -= 50
            model.sync(Self.window(low...high, newest: 20_000))
            if high - low + 1 > 1600 {
                let reader = Self.bar(model, at: low + 20, into: 3)
                high = low + 1399
                model.sync(Self.window(low...high, newest: 20_000))
                let trimmed = Self.bar(model, at: low + 20, into: 3)
                #expect(abs(trimmed.top - reader.top) < 0.0001, "the trim at \(low) moved the bar \(trimmed.top - reader.top)")
            }
            last = Self.bar(model, at: low).top
        }
        // All 10,050 messages are known now: back down, nothing may change but the scroll.
        let all = model.all
        var down: [Int: CGFloat] = [:]
        while high < 20_000 {
            let reader = Self.bar(model, at: high - 20, into: 3)
            high = min(20_000, high + 50)
            model.sync(Self.window(low...high, newest: 20_000))
            #expect(abs(Self.bar(model, at: high - 70, into: 3).top - reader.top) < 0.0001, "the page at \(high) moved the bar")
            if high - low + 1 > 1600 {
                let kept = Self.bar(model, at: high - 20, into: 3)
                low = high - 1399
                model.sync(Self.window(low...high, newest: 20_000))
                #expect(abs(Self.bar(model, at: high - 20, into: 3).top - kept.top) < 0.0001, "the trim at \(high) moved the bar")
            }
            #expect(abs(model.all - all) < 0.01)
            let now = Self.bar(model, at: low).top
            #expect(now >= last - 0.0001, "the bar ran backward at \(low)")
            last = now
            down[low] = now
        }
        // Up again through the same pages, read from the server once more: each row stands
        // where it stood on the way down.
        var compared = 0
        while low > 10_000 {
            low = max(9_951, low - 50)
            model.sync(Self.window(low...high, newest: 20_000))
            if high - low + 1 > 1600 {
                high = low + 1399
                model.sync(Self.window(low...high, newest: 20_000))
            }
            #expect(abs(model.all - all) < 0.01)
            let now = Self.bar(model, at: low).top
            #expect(now <= last + 0.0001, "the bar ran backward at \(low)")
            last = now
            if let was = down[low] {
                compared += 1
                #expect(abs(now - was) < 0.0001, "message \(low) stood at \(was) on the way down and \(now) on the way up")
            }
        }
        #expect(compared > 20)
        #expect(abs(Self.bar(model, at: 9_951).top - 3) < 0.0001, "the first message known is the top of the track")
    }

    @Test func theBarMovesInProportionToTheScroll() {
        var model = Model()
        model.sync(Self.window(1...1800, newest: 1800))
        model.sync(Self.window(401...1800, newest: 1800))
        let window = model.window
        let range = model.all - Self.screen
        var y: CGFloat = 100
        var previous = model.geometry(top: y, bottom: y + Self.screen, track: Self.track)
        while y + Self.screen < window.contentHeight - 300 {
            y += 37.25
            let next = model.geometry(top: y, bottom: y + Self.screen, track: Self.track)
            let step = next.bar.top - previous.bar.top
            #expect(abs(step - 37.25 * next.travel / range) < 0.0001, "at \(y) the bar stepped \(step)")
            previous = next
        }
    }

    // MARK: The conversation grows

    @Test func aPageNobodyHadGrowsTheConversation() {
        var model = Model()
        model.sync(Self.window(1001...1100, newest: 1100))
        let all = model.all
        let reader = Self.bar(model, at: 1050)
        model.sync(Self.window(951...1100, newest: 1100))
        var page: CGFloat = 0
        for seq in 951...1000 { page += Self.height(seq) }
        #expect(abs(model.all - all - page) < 0.01)
        #expect(model.known == 951...1100)
        // The same row is farther down a longer conversation: the bar moved down.
        #expect(Self.bar(model, at: 1050).top > reader.top)
    }

    @Test func aNewMessageLeavesAFollowingReaderAtTheEnd() {
        var model = Model()
        model.sync(Self.window(1...300, newest: 300, tail: 10))
        var content = model.window.contentHeight
        var bar = model.geometry(top: content - Self.screen, bottom: content, track: Self.track).bar
        #expect(abs(bar.top + bar.length - (Self.track - 3)) < 0.0001)
        model.sync(Self.window(1...301, newest: 301, tail: 10))
        content = model.window.contentHeight
        bar = model.geometry(top: content - Self.screen, bottom: content, track: Self.track).bar
        #expect(abs(bar.top + bar.length - (Self.track - 3)) < 0.0001)
    }

    /// As the system's indicator does when content is added below: what is above the reader
    /// stays, what is below grows.
    @Test func aNewMessageUnderAReaderInHistoryAddsBelowThem() {
        var model = Model()
        model.sync(Self.window(1...300, newest: 300))
        let was = model.geometry(top: 2000, bottom: 2700, track: Self.track)
        model.sync(Self.window(1...301, newest: 301))
        let now = model.geometry(top: 2000, bottom: 2700, track: Self.track)
        #expect(abs(now.before - was.before) < 0.0001)
        #expect(abs(now.after - was.after - Self.height(301)) < 0.0001)
    }

    @Test func messagesArrivingBelowAWindowFarUpAddBelowIt() throws {
        var model = Model()
        model.sync(Self.window(1...1800, newest: 1800))
        model.sync(Self.window(1...1400, newest: 1800))
        let was = model.geometry(top: 2000, bottom: 2700, track: Self.track)
        model.know(oldest: nil, newest: 1810)
        let now = model.geometry(top: 2000, bottom: 2700, track: Self.track)
        let each = try #require(model.estimate)
        #expect(abs(now.before - was.before) < 0.0001)
        #expect(abs(now.after - was.after - each * 10) < 0.001)
        // Told again, nothing more.
        model.know(oldest: nil, newest: 1810)
        #expect(model.geometry(top: 2000, bottom: 2700, track: Self.track) == now)
    }

    @Test func aReplyThatGrowsInPlaceWeighsMore() {
        var model = Model()
        model.sync(Self.window(1...300, newest: 300))
        let all = model.all
        model.sync(Self.window(1...300, newest: 300) { $0 == 300 ? Self.height($0) + 250 : Self.height($0) })
        #expect(abs(model.all - all - 250) < 0.001)
    }

    @Test func aRowThatChangesAsItsNeighboursComeAndGoKeepsItsWeight() {
        var model = Model()
        model.sync(Self.window(51...1800, newest: 1800))
        // The older side goes, and the window's new first row draws a date above itself.
        let dated: (Int) -> CGFloat = { $0 == 101 ? Self.height($0) + 29 : Self.height($0) }
        let all = model.all
        let before = Self.bar(model, at: 900, into: 7)
        model.sync(Self.window(101...1800, newest: 1800, height: dated))
        #expect(abs(model.all - all) < 0.001)
        #expect(abs(Self.bar(model, at: 900, into: 7).top - before.top) < 0.0001)
        // The page comes back, and the row is as it was.
        model.sync(Self.window(51...1700, newest: 1800))
        #expect(abs(model.all - all) < 0.001)
        #expect(abs(Self.bar(model, at: 900, into: 7).top - before.top) < 0.0001)
    }

    /// The oldest message known was measured as the transcript's first row, under the date the
    /// transcript draws above its first row. When a page nobody had lands above it, it is
    /// measured again: every message weighs what it measures among its neighbours, not what it
    /// measured at a page's edge.
    @Test func theFirstRowIsMeasuredAgainWhenANewPageLandsAboveIt() {
        var model = Model()
        let dated: (Int) -> (Int) -> CGFloat = { first in { $0 == first ? Self.height($0) + 29 : Self.height($0) } }
        model.sync(Self.window(1751...1800, newest: 1800, height: dated(1751)))
        var low = 1751
        while low > 1001 {
            low -= 50
            model.sync(Self.window(low...1800, newest: 1800, height: dated(low)))
        }
        var content: CGFloat = 29
        for seq in 1001...1800 { content += Self.height(seq) }
        // 16 pages: one date, not 16.
        #expect(abs(model.all - content) < 0.001)
    }

    /// The screen rests on the row that says an older page is loading, above the oldest row
    /// held. The page (known) lands and the rows on screen stay where they are: the bar does
    /// too.
    @Test func aPageLandingUnderAScreenOnTheLoadingRowChangesNothing() {
        var model = Model()
        model.sync(Self.window(1...1800, newest: 1800))
        var trimmed = Self.window(401...1800, newest: 1800)
        // 44 pt of loading row above the oldest row held.
        trimmed.start = 44
        trimmed.ends = trimmed.ends.map { $0 + 44 }
        trimmed.contentHeight += 44
        model.sync(trimmed)
        // The screen's top edge is 30 pt above the oldest row held.
        let before = model.geometry(top: 14, bottom: 14 + Self.screen, track: Self.track).bar
        var paged = Self.window(351...1800, newest: 1800)
        paged.start = 44
        paged.ends = paged.ends.map { $0 + 44 }
        paged.contentHeight += 44
        model.sync(paged)
        // The same rows at the same place on screen: 30 pt above message 401's top.
        let y = Self.top(of: 401, in: paged) - 30
        let after = model.geometry(top: y, bottom: y + Self.screen, track: Self.track).bar
        #expect(abs(after.top - before.top) < 0.0001)
        #expect(abs(after.length - before.length) < 0.0001)
    }

    @Test func aDeletedMessageLeavesTheConversationShorter() {
        var model = Model()
        model.sync(Self.window(1...300, newest: 300))
        let all = model.all
        var gone = Self.window(1...300, newest: 300)
        let index = 149
        let removed = gone.ends[index] - gone.ends[index - 1]
        gone.seqs.remove(at: index)
        gone.ends.remove(at: index)
        for later in index..<gone.ends.count { gone.ends[later] -= removed }
        gone.contentHeight -= removed
        model.sync(gone)
        #expect(abs(model.all - all + removed) < 0.001)
    }

    // MARK: History the phone holds but this screen has not measured

    @Test func historyFromAnEarlierRunWeighsTheSameBeforeAndAfterItIsMeasured() throws {
        var model = Model()
        model.sync(Self.window(4901...5000, newest: 5000))
        model.know(oldest: 1, newest: nil)
        #expect(model.known == 1...5000)
        let each = try #require(model.estimate)
        var measured: CGFloat = 0
        for seq in 4901...5000 { measured += Self.height(seq) }
        #expect(abs(each - measured / 100) < 0.001)
        #expect(abs(model.all - (measured + each * 4900)) < 0.5)
        // The reader's place in the rows held is the same row of the whole.
        let all = model.all
        var low = 4901
        var last = Self.bar(model, at: low).top
        while low > 1 {
            let reader = Self.bar(model, at: low + 10, into: 5)
            low = max(1, low - 50)
            model.sync(Self.window(low...min(5000, low + 1599), newest: 5000))
            let landed = Self.bar(model, at: low + 60, into: 5)
            #expect(abs(landed.top - reader.top) < 0.0001, "the page at \(low) moved the bar \(landed.top - reader.top)")
            #expect(abs(model.all - all) < 0.5, "the conversation changed length at \(low): \(model.all - all)")
            #expect(model.estimate == each)
            let now = Self.bar(model, at: low).top
            #expect(now <= last + 0.0001)
            last = now
        }
        #expect(abs(Self.bar(model, at: 1).top - 3) < 0.0001)
    }

    @Test func whatAnEarlierRunMeasuredIsUsedForWhatThisOneHasNot() {
        var stored = ConversationSeqWeights()
        for seq in 1...5000 { stored[seq] = Self.height(seq) }
        var model = Model()
        model.restore(stored, estimate: 123)
        model.sync(Self.window(4901...5000, newest: 5000))
        model.know(oldest: 1, newest: nil)
        var whole: CGFloat = 0
        for seq in 1...5000 { whole += Self.height(seq) }
        #expect(abs(model.all - whole) < 0.5)
        // So the bar moves with the content there as it does where rows are held.
        model.sync(Self.window(3401...5000, newest: 5000))
        var exact = Model(kind: .held)
        exact.sync(Self.window(1...5000, newest: 5000))
        let ours = Self.bar(model, at: 3500, into: 9)
        let theirs = Self.bar(exact, at: 3500, into: 9)
        #expect(abs(ours.top - theirs.top) < 0.01)
    }

    @Test func aStretchToldBeforeTheFirstLayoutCounts() {
        var model = Model()
        model.know(oldest: 200, newest: nil)
        model.sync(Self.window(901...1000, newest: 1000))
        #expect(model.known == 200...1000)
        // The conversation's first message is in the window: nothing is older, whatever was told.
        var whole = Model()
        whole.know(oldest: -50, newest: nil)
        whole.sync(Self.window(1...100, newest: 100))
        #expect(whole.known == 1...100)
    }

    // MARK: Ends

    @Test func pulledPastTheOldestRowHeldTheBarIsSqueezedOnlyAtTheConversationsStart() {
        var model = Model()
        model.sync(Self.window(1...1800, newest: 1800))
        #expect(model.geometry(top: -40, bottom: 660, track: Self.track).over == -40)
        model.sync(Self.window(401...1800, newest: 1800))
        let edge = model.geometry(top: -40, bottom: 660, track: Self.track)
        #expect(edge.over == 0)
        #expect(edge.bar.length == 36)
    }

    @Test func theJumpToTheNewestMessageEndsAtTheEnd() {
        var model = Model()
        model.sync(Self.window(1...1800, newest: 1800))
        model.sync(Self.window(1...1400, newest: 1800))
        let all = model.all
        model.sync(Self.window(1701...1800, newest: 1800))
        #expect(abs(model.all - all) < 0.01)
        let content = model.window.contentHeight
        let bar = model.geometry(top: content - Self.screen, bottom: content, track: Self.track).bar
        #expect(abs(bar.top + bar.length - (Self.track - 3)) < 0.0001)
    }

    @Test func aBarsPlaceLeadsBackToTheSameRow() {
        var model = Model()
        model.sync(Self.window(1...1800, newest: 1800))
        model.sync(Self.window(401...1800, newest: 1800))
        let y = Self.top(of: 900, in: model.window) + 11
        let geometry = model.geometry(top: y, bottom: y + Self.screen, track: Self.track)
        let back = model.contentY(before: geometry.before)
        #expect(back.side == 0)
        #expect(abs(back.y - y) < 0.001)
        // A place above the rows held is above them.
        #expect(model.contentY(before: 10).side == -1)
    }

    // MARK: The ways tried first

    /// Measured against the same trim, so the difference is on record: the mean of the rows held
    /// changes when rows leave, and with it everything said to lie outside them.
    @Test func theMeanOfTheRowsHeldMovesTheBarWhenTheWindowDoes() {
        var mean = Model(kind: .mean), ours = Model()
        // Tall messages in the first 400, short ones after.
        let lumpy: (Int) -> CGFloat = { $0 <= 400 ? 300 : 40 }
        let before = Self.window(1...1800, newest: 1800, height: lumpy)
        let after = Self.window(401...1800, newest: 1800, height: lumpy)
        mean.sync(before)
        ours.sync(before)
        let meanWas = Self.bar(mean, at: 1500).top, oursWas = Self.bar(ours, at: 1500).top
        #expect(abs(meanWas - oursWas) < 0.0001)
        mean.sync(after)
        ours.sync(after)
        #expect(abs(Self.bar(mean, at: 1500).top - meanWas) > 5)
        #expect(abs(Self.bar(ours, at: 1500).top - oursWas) < 0.0001)
    }

    /// Remembered heights with a running mean for the rest move the bar each time a message
    /// known only by number is measured.
    @Test func replacingAnEstimateWithAMeasureMovesTheBar() {
        var heights = Model(kind: .heights)
        heights.sync(Self.window(4901...5000, newest: 5000) { _ in 40 })
        heights.know(oldest: 1, newest: nil)
        let was = Self.bar(heights, at: 4950).top
        // The page above is all tall messages.
        heights.sync(Self.window(4801...5000, newest: 5000) { $0 <= 4900 ? 400 : 40 })
        #expect(abs(Self.bar(heights, at: 4950).top - was) > 1)
    }

    /// Padding that takes what leaves and gives what comes back holds through a trim, and is
    /// wrong by whatever its first guess was when the reader reaches the end it stood for.
    @Test func paddingHoldsThroughATrimAndIsWrongAtTheEnd() {
        var extent = Model(kind: .extent)
        extent.sync(Self.window(1...1800, newest: 1800))
        let was = Self.bar(extent, at: 1500).top
        extent.sync(Self.window(201...1800, newest: 1800))
        #expect(abs(Self.bar(extent, at: 1500).top - was) < 0.0001)
        // History known only by number is padded at the mean of the rows held.
        var guess = Model(kind: .extent)
        guess.sync(Self.window(4901...5000, newest: 5000) { _ in 40 })
        guess.know(oldest: 4501, newest: nil)
        let all = guess.all
        // It was all tall: the padding runs out long before the first message.
        guess.sync(Self.window(4801...5000, newest: 5000) { $0 <= 4900 ? 400 : 40 })
        guess.sync(Self.window(4501...5000, newest: 5000) { $0 <= 4900 ? 400 : 40 })
        #expect(guess.all - all > 1000)
    }

    // MARK: The weights

    @Test func weightsAddUpOverAnyStretch() {
        var weights = ConversationSeqWeights()
        var whole = 0.0
        for seq in stride(from: 900, through: -700, by: -1) where seq % 3 != 0 {
            weights[seq] = CGFloat(seq + 1000)
            whole += Double(seq + 1000)
        }
        #expect(weights.count == 1067)
        #expect(abs(weights.sum - whole) < 0.001)
        var part = 0.0, count = 0
        for seq in -300..<515 where seq % 3 != 0 {
            part += Double(seq + 1000)
            count += 1
        }
        let tally = weights.tally(-300..<515)
        #expect(tally.count == count)
        #expect(abs(tally.sum - part) < 0.001)
        #expect(weights[3] == nil)
        #expect(weights[4] == 1004)
        #expect(weights[100_000] == nil)
        weights[4] = nil
        #expect(weights[4] == nil)
        #expect(weights.count == 1066)
        #expect(weights.tally(5000..<6000).count == 0)
        // As stored and read back.
        let copy = ConversationSeqWeights(base: weights.base, values: weights.values)
        #expect(copy == weights)
        #expect(abs(copy.tally(-300..<515).sum - weights.tally(-300..<515).sum) < 0.001)
    }
}
