import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileFeed

/// MEM-CAP: the rows the Feed holds in memory are capped however far back the person reads.
/// Before, every page read back from disk (`loadOlderPage`) raised the window, so a reader who
/// walked back through 10,000 events held all 10,000. Now the window slides: past
/// `FeedStore.memoryCap` (1,000) its newest events go to disk and come back (`loadNewerPage`) as the
/// reader returns toward the top.
@MainActor
@Suite(.serialized) struct FeedMemoryCapTests {
    /// The cap the acceptance states, written out so the walk fails on a store without one.
    static let cap = 1000
    /// The window's own bound while it slides: the cap less the head of newest events kept while deep.
    static let window = FeedStore.slideCap
    static let events = 10_000
    static let bodyBytes = 1024

    /// `count` events, oldest `e0`, newest last id, arriving the way a busy Mac's history does.
    static func store(events count: Int, ask: Int? = nil) -> FeedStore {
        let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        store.useSpill(FeedSpillTests.spill())
        for start in stride(from: 0, to: count, by: 500) {
            store.mergeHistory((start..<min(count, start + 500)).map {
                FeedSpillTests.item($0, ask: $0 == ask, bytes: bodyBytes)
            })
        }
        return store
    }

    static func number(_ id: String) -> Int? { Int(id.dropFirst()) }

    /// The window is one run of consecutive events, newest first: in order, nothing twice, no gap.
    static func isOneRun(_ items: [FeedItem], skipping: Set<Int> = []) -> Bool {
        let numbers = items.compactMap { number($0.id) }
        guard numbers.count == items.count else { return false }
        return zip(numbers, numbers.dropFirst()).allSatisfy { newer, older in
            newer > older && ((older + 1)..<newer).allSatisfy(skipping.contains)
        }
    }

    /// 10,000 events, walked to the oldest a page at a time: the Feed never holds more than the cap,
    /// and what it holds in memory (`residentBytes`: its rows as JSON, the rows short of a page and
    /// the ids of the events on disk) stays flat once the window is full.
    @Test func walkingToTheOldestHoldsAtMostTheCap() async {
        let store = Self.store(events: Self.events)
        defer { store.useSpill(nil) }
        let rowBytes = (try? JSONEncoder().encode([FeedSpillTests.item(Self.events - 1, bytes: Self.bodyBytes)]))?.count ?? 0
        let startBytes = store.residentBytes()
        var maxRows = store.items.count, maxBytes = startBytes, atCapBytes = 0, steps = 0, over = 0
        while store.olderOnDisk > 0, steps < 200 {
            await store.loadOlderPage()
            steps += 1
            let bytes = store.residentBytes()
            maxRows = max(maxRows, store.rowsHeld())
            maxBytes = max(maxBytes, bytes)
            if store.rowsHeld() > Self.cap { over += 1 }
            // Full once the window slid (the head of newest events is held from then on).
            if atCapBytes == 0, store.newerOnDisk > 0 { atCapBytes = bytes }
        }
        let endBytes = store.residentBytes()
        let line = "MEMCAP feed events=\(Self.events) body=\(Self.bodyBytes)B cap=\(Self.cap) steps=\(steps) maxRows=\(maxRows) endRows=\(store.items.count) row=\(rowBytes)B startBytes=\(startBytes) atCapBytes=\(atCapBytes) maxBytes=\(maxBytes) endBytes=\(endBytes)"
        print(line)
        Attachment.record(line, named: "memcap-walk-older.txt")
        #expect(store.olderOnDisk == 0)
        #expect(store.items.last?.id == "e0", "the walk did not reach the oldest event")
        #expect(over == 0, "\(over) of \(steps) pages left more than \(Self.cap) events in memory (at most \(maxRows))")
        #expect(maxRows <= Self.cap)
        // Flat: once the window is full, the reading moves by the ids on disk and the newer spill's rows
        // short of a page (empty when the window first slid), never by rows.
        #expect(atCapBytes > 0 && maxBytes <= atCapBytes + atCapBytes / 10 + 100 * rowBytes,
                "memory grew past the cap: \(atCapBytes) at the cap, \(maxBytes) at most")
        // The bound: the cap's rows, a page short on each spill, and 16 bytes per event's id.
        let bound = (Self.cap + 2 * 100) * rowBytes + Self.events * 16
        #expect(maxBytes <= bound, "\(maxBytes) bytes held, bound \(bound)")
    }

    /// A filter with few matches reads back from disk until it reaches the cap, and stops there.
    @Test func aFilteredFeedReadsBackNoMoreThanTheCap() async {
        let store = Self.store(events: Self.events)
        defer { store.useSpill(nil) }
        store.filter = .errors
        var maxRows = store.items.count, steps = 0
        while steps < 200 {
            let before = (store.olderOnDisk, store.items.count)
            await store.loadOlderPage()
            steps += 1
            maxRows = max(maxRows, store.items.count)
            if (store.olderOnDisk, store.items.count) == before { break }
        }
        #expect(maxRows <= Self.cap, "a filtered Feed held \(maxRows) events")
        #expect(store.visibleItems.isEmpty)
    }

    /// The way back: the reader at the oldest event walks to the top a page at a time. The newest
    /// events come back in order with nothing twice, live events that came meanwhile come last (and
    /// were counted for the pill instead of landing above the reader), and the window stays capped.
    @Test func walkingBackToTheTopBringsTheNewestBackInOrder() async {
        #expect(FeedStore.memoryCap == Self.cap)
        let store = Self.store(events: Self.events)
        defer { store.useSpill(nil) }
        var steps = 0
        while store.olderOnDisk > 0, steps < 200 {
            await store.loadOlderPage()
            steps += 1
        }
        #expect(store.items.count == Self.window)
        #expect(store.newerOnDisk == Self.events - Self.window)

        // 30 live events while the reader is deep: they wait above the window, counted as new.
        let deepTop = store.items.first?.id
        for index in Self.events..<(Self.events + 30) {
            store.insert(FeedSpillTests.item(index, bytes: Self.bodyBytes), atTop: true)
        }
        #expect(store.items.first?.id == deepTop, "a live event landed above the reader")
        #expect(store.items.count == Self.window)
        #expect(store.unseenNewIDs.count == 30)
        // Reaching the top of the window does not count them seen: the Feed's top is above it.
        store.clearUnseen()
        #expect(store.unseenNewIDs.count == 30)
        // The Mac re-reports its newest history (on disk above the window): nothing comes back early.
        store.mergeHistory(((Self.events - 256)..<Self.events).map { FeedSpillTests.item($0, bytes: Self.bodyBytes) })
        #expect(store.items.first?.id == deepTop)
        #expect(store.items.count == Self.window)
        // The baseline: the deep window and the 30 arrivals waiting in memory.
        let deepBytes = store.residentBytes()

        var over = 0, broken = 0, maxBytes = 0
        steps = 0
        while store.newerOnDisk > 0, steps < 200 {
            await store.loadNewerPage()
            steps += 1
            if store.rowsHeld() > Self.cap { over += 1 }
            if !Self.isOneRun(store.items) { broken += 1 }
            maxBytes = max(maxBytes, store.residentBytes())
        }
        let line = "MEMCAP feed walk-newer steps=\(steps) rows=\(store.items.count) deepBytes=\(deepBytes) maxBytes=\(maxBytes)"
        print(line)
        Attachment.record(line, named: "memcap-walk-newer.txt")
        #expect(over == 0, "\(over) pages left more than \(Self.cap) events in memory")
        #expect(broken == 0, "\(broken) pages left the window out of order, with a gap or a duplicate")
        #expect(store.items.first?.id == "e\(Self.events + 29)")
        #expect(store.items.map(\.id) == (Self.events + 30 - Self.window ..< Self.events + 30).reversed().map { "e\($0)" })
        #expect(maxBytes <= deepBytes + deepBytes / 10, "memory grew on the way back: \(deepBytes) deep, \(maxBytes) at most")
        // The arrivals are in the list now: it counts them above the reader, the store no longer does.
        #expect(store.unseenNewIDs.isEmpty)

        // At the top the window goes back to its 500 newest.
        store.restoreWindow()
        #expect(store.items.map(\.id) == (Self.events + 30 - FeedStore.memoryLimit ..< Self.events + 30).reversed().map { "e\($0)" })
    }

    /// Back at the top in one step (the pill's jump, or a fling past the window's top): the Feed
    /// shows its newest at once, and everything else is still there below, read back once each in
    /// order. What the person or the Mac did to events above the window while it was away holds.
    @Test func returningToTheNewestKeepsEveryEventOnceAndWhatWasDone() async {
        let total = 3000
        let store = Self.store(events: total)
        defer { store.useSpill(nil) }
        while store.olderOnDisk > 0 { await store.loadOlderPage() }
        #expect(store.items.first?.id == "e\(Self.window - 1)")
        // 150 arrivals: a page of them goes to disk, 50 wait in memory.
        for index in total..<(total + 150) { store.insert(FeedSpillTests.item(index), atTop: true) }
        #expect(store.newerOnDisk == total - Self.window + 150)
        store.markRead(["e2900", "e3050", "e3100"])
        store.remove("e2901")
        store.remove("e3120")

        await store.returnToNewest()
        #expect(store.newerOnDisk == 0)
        // While it ran, the window's top rows and the pages it gathered stayed within the cap.
        #expect(store.returnPeakRows <= Self.cap, "the return held \(store.returnPeakRows) rows")
        #expect(store.items.count == FeedStore.memoryLimit)
        #expect(store.items.first?.id == "e3149")
        #expect(store.unseenNewIDs.isEmpty)
        #expect(Self.isOneRun(store.items, skipping: [2901, 3120]))
        for id in ["e2900", "e3050", "e3100"] { #expect(store.item(id: id)?.isRead == true, "\(id) came back unread") }

        var seen = Set(store.items.map(\.id))
        var broken = 0
        while store.olderOnDisk > 0 {
            await store.loadOlderPage()
            if store.items.count > Self.cap { broken += 1 }
            if !Self.isOneRun(store.items, skipping: [2901, 3120]) { broken += 1 }
            seen.formUnion(store.items.map(\.id))
        }
        #expect(broken == 0)
        #expect(store.items.last?.id == "e0")
        #expect(seen.count == total + 150 - 2)
        #expect(!seen.contains("e2901") && !seen.contains("e3120"))
        // And back again from the oldest: the same newest 500.
        await store.returnToNewest()
        #expect(store.items.count == FeedStore.memoryLimit)
        #expect(store.items.first?.id == "e3149")
        #expect(store.item(id: "e2900")?.isRead == true)
    }

    /// A live event that comes in while a jump from deep runs (the head shown, more than a window of newer
    /// events on disk) is the Feed's newest when the return lands, and is there once: it does not go to the
    /// older spill with the window (app probe 35123444: the pill's landing showed stress-live-300, then 296).
    @Test func anArrivalDuringTheJumpStaysTheNewestThroughTheReturn() async {
        let total = 3000
        let store = Self.store(events: total)
        defer { store.useSpill(nil) }
        while store.olderOnDisk > 0 { await store.loadOlderPage() }
        #expect(store.newerOnDisk > FeedStore.memoryLimit)
        #expect(store.showHead())
        store.insert(FeedSpillTests.item(total), atTop: true)
        #expect(store.items.first?.id == "e\(total)", "the arrival did not land above the head")

        await store.returnToNewest()
        #expect(store.newerOnDisk == 0)
        #expect(store.items.first?.id == "e\(total)", "the return put \(store.items.first?.id ?? "none") first, not the arrival")
        #expect(store.items.count == FeedStore.memoryLimit)
        #expect(Self.isOneRun(store.items))
        var seen = [String: Int]()
        for item in store.items { seen[item.id, default: 0] += 1 }
        var broken = 0
        while store.olderOnDisk > 0 {
            let before = Set(store.items.map(\.id))
            await store.loadOlderPage()
            if !Self.isOneRun(store.items) { broken += 1 }
            for item in store.items where !before.contains(item.id) { seen[item.id, default: 0] += 1 }
        }
        #expect(broken == 0, "the window broke its order \(broken) times walking down")
        #expect(seen["e\(total)"] == 1, "the arrival showed \(seen["e\(total)"] ?? 0) times")
        #expect(seen.count == total + 1)
    }

    /// A list whose top and end show together (`loadOlder(slides: false)`) reads back to the cap and
    /// stops, instead of sliding back and forth between its two edges.
    @Test func aShortListReadsBackToTheCapAndStops() async {
        let store = Self.store(events: 3000)
        defer { store.useSpill(nil) }
        var steps = 0
        while steps < 100 {
            let before = (store.olderOnDisk, store.items.count)
            await store.loadOlderPage(slides: false)
            steps += 1
            if (store.olderOnDisk, store.items.count) == before { break }
        }
        #expect(store.items.count == Self.cap)
        #expect(store.newerOnDisk == 0)
        #expect(store.items.first?.id == "e2999")
        #expect(store.olderOnDisk == 3000 - Self.cap)
    }

    /// The top reached while a page is still on its way (the pill's jump passes the first rows, which
    /// ask for the next newer page): the return to the newest runs when that page lands.
    @Test func reachingTheTopDuringAPageLoadStillReturnsToTheNewest() async {
        let store = Self.store(events: 3000)
        defer { store.useSpill(nil) }
        while store.olderOnDisk > 0 { await store.loadOlderPage() }
        let page = Task { await store.loadNewerPage() }
        var spins = 0
        while !store.isLoadingNewer, spins < 1000 {
            await Task.yield()
            spins += 1
        }
        #expect(store.isLoadingNewer)
        store.restoreWindow()
        await page.value
        let deadline = Date().addingTimeInterval(10)
        while store.newerOnDisk > 0 || store.isLoadingNewer, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.newerOnDisk == 0)
        #expect(store.items.first?.id == "e2999")
        #expect(store.items.count == FeedStore.memoryLimit)
    }

    /// Reads and withdrawals that come while the return to the newest holds rows between pages
    /// (they are neither on disk nor in the Feed then) still hold when those rows show.
    @Test func readsAndRemovalsDuringTheReturnHold() async {
        let store = Self.store(events: 3000)
        defer { store.useSpill(nil) }
        while store.olderOnDisk > 0 { await store.loadOlderPage() }
        #expect(store.newerOnDisk == 3000 - Self.window)
        let task = Task { await store.returnToNewest() }
        // Pages come back nearest the window first: wait until the return holds some of the newest 500.
        let deadline = Date().addingTimeInterval(30)
        while store.returningIDs.compactMap(Self.number).filter({ $0 >= 2500 }).count < 2, Date() < deadline {
            await Task.yield()
        }
        let held = store.returningIDs.compactMap(Self.number).filter { $0 >= 2500 }.sorted()
        #expect(held.count >= 2, "the return held no rows of the newest 500 to act on")
        let read = held.first.map { "e\($0)" } ?? "none", removed = held.last.map { "e\($0)" } ?? "none"
        store.markRead([read])
        store.remove(removed)
        await task.value
        #expect(store.items.first?.id == "e2999" || removed == "e2999")
        #expect(store.item(id: read)?.isRead == true, "\(read), read while the return held it, came back unread")
        #expect(store.item(id: removed) == nil, "\(removed), withdrawn while the return held it, came back")
        #expect(Set(store.items.map(\.id)).count == store.items.count)
    }

    /// Back and forth in the middle of history: down to the cap, up a page, down again, and so on. The
    /// window stays one run of consecutive events at every step (the newer stack's floor follows the
    /// pages read back, so a row dropped again goes onto the stack in order), never over the cap.
    @Test func backAndForthKeepsTheWindowInOrder() async {
        let store = Self.store(events: 6000)
        defer { store.useSpill(nil) }
        var broken: [String] = [], over = 0, steps = 0
        func check(_ step: String) {
            steps += 1
            if store.rowsHeld() > Self.cap { over += 1 }
            if !Self.isOneRun(store.items) {
                broken.append("\(step): \(store.items.first?.id ?? "-")...\(store.items.last?.id ?? "-") (\(store.items.count))")
            }
        }
        for _ in 0..<15 {
            await store.loadOlderPage()
            check("down")
        }
        for round in 0..<6 {
            for _ in 0..<(round % 3 + 1) {
                await store.loadNewerPage()
                check("up \(round)")
            }
            for _ in 0..<(round % 2 + 2) {
                await store.loadOlderPage()
                check("down \(round)")
            }
        }
        // And all the way back up: every event above the window comes back once, in order.
        while store.newerOnDisk > 0 {
            await store.loadNewerPage()
            check("top")
        }
        #expect(broken.isEmpty, "the window broke order or had a gap: \(broken.prefix(5))")
        #expect(over == 0)
        #expect(store.items.first?.id == "e5999")
        #expect(steps > 30)
    }

    /// An event the Mac reports late, at a time between the window and the newest events on disk, is
    /// history, not new: it waits above the window and comes back at its place in time.
    @Test func aLateEventAboveTheWindowComesBackAtItsTime() async {
        let store = Self.store(events: 3000)
        defer { store.useSpill(nil) }
        while store.olderOnDisk > 0 { await store.loadOlderPage() }
        // e1500 was never reported; the Mac reports it now (another Mac's ledger, read late).
        var late = FeedSpillTests.item(1500, bytes: Self.bodyBytes)
        late.id = "late"
        late.createdAt = late.createdAt.addingTimeInterval(0.5)
        store.mergeHistory([late])
        #expect(store.item(id: "late") == nil, "the late event landed above the reader")
        #expect(store.unseenNewIDs.isEmpty, "a late history event counted as new")
        var placed = 0, misplaced = 0
        while store.newerOnDisk > 0 {
            await store.loadNewerPage()
            let ids = store.items.map(\.id)
            guard let at = ids.firstIndex(of: "late") else { continue }
            // At the window's bottom once e1500 went back to disk below it.
            let below = at + 1 < ids.count ? ids[at + 1] == "e1500" : true
            if at > 0, ids[at - 1] == "e1501", below { placed += 1 } else { misplaced += 1 }
        }
        #expect(placed > 0 && misplaced == 0, "the late event showed \(placed) times between e1501 and e1500, \(misplaced) elsewhere")
        #expect(store.unseenNewIDs.isEmpty)
    }

    /// An ask the window slid past while it waited (kept on top of the window), then answered on the
    /// Mac while the reader is still deep: it goes with the rows above the window, at its time, and
    /// the window stays one run; back at the newest it is in order with nothing twice.
    @Test func anAskAnsweredWhileDeepGoesBackToItsPlace() async {
        let store = Self.store(events: 3000, ask: 2500)
        defer { store.useSpill(nil) }
        while store.olderOnDisk > 0 { await store.loadOlderPage() }
        #expect(store.items.first?.id == "e2500")
        store.resolveElsewhere("e2500", text: "Answered")
        // The Mac re-reports its history: the answered ask leaves the window's top.
        store.mergeHistory([FeedSpillTests.item(10, bytes: Self.bodyBytes)])
        #expect(store.item(id: "e2500") == nil, "the answered ask stayed on top of the deep window")
        #expect(Self.isOneRun(store.items))
        #expect(store.unseenNewIDs.isEmpty)
        var broken = 0
        while store.newerOnDisk > 0 {
            await store.loadNewerPage()
            if !Self.isOneRun(store.items) { broken += 1 }
        }
        #expect(broken == 0)
        #expect(store.item(id: "e2500")?.resolution == "Answered")
        #expect(store.items.first?.id == "e2999")
    }

    /// A team switch while a return to the newest runs: the new team's rows show, none behind the pill.
    @Test func aReplacedFeedDuringAReturnShowsItsRows() async {
        let store = Self.store(events: 3000)
        defer { store.useSpill(nil) }
        while store.olderOnDisk > 0 { await store.loadOlderPage() }
        let task = Task { await store.returnToNewest() }
        let deadline = Date().addingTimeInterval(30)
        while store.returningIDs.isEmpty, Date() < deadline { await Task.yield() }
        #expect(!store.returningIDs.isEmpty)
        store.useSpill(FeedSpillTests.spill())
        store.replaceAll((5000..<5100).map { FeedSpillTests.item($0) })
        await task.value
        #expect(store.items.count == 100)
        #expect(store.items.first?.id == "e5099")
        #expect(store.newerOnDisk == 0)
        #expect(store.unseenNewIDs.isEmpty)
    }

    /// The list's bound near the reader: a slide drops no event at or past it. A page that does not
    /// fit comes in part, the rest back to disk in order, and none fits means nothing is read.
    @Test func theReadersBoundLimitsEachSlide() async {
        let store = Self.store(events: 3000)
        defer { store.useSpill(nil) }
        for _ in 0..<3 { await store.loadOlderPage() }
        #expect(store.items.count == Self.window)
        #expect(store.items.first?.id == "e2999" && store.items.last?.id == "e2200")
        func time(_ index: Int) -> Date { FeedSpillTests.item(index).createdAt }

        // The reader near the window's top: only the 49 events above e2950 may go.
        await store.loadOlderPage(keepingFrom: time(2950))
        #expect(store.items.first?.id == "e2950")
        #expect(store.items.last?.id == "e2151")
        #expect(store.items.count == Self.window)
        #expect(Self.isOneRun(store.items))
        #expect(store.olderOnDisk == 2200 - 49)
        // No room left above the bound: nothing is read.
        await store.loadOlderPage(keepingFrom: time(2950))
        #expect(store.items.first?.id == "e2950" && store.items.last?.id == "e2151")
        // Unbounded: what went back to disk comes back first, in order, then a whole page.
        await store.loadOlderPage()
        #expect(store.items.last?.id == "e2100")
        #expect(Self.isOneRun(store.items))
        await store.loadOlderPage()
        #expect(store.items.last?.id == "e2000")
        #expect(Self.isOneRun(store.items))

        // The reader near the window's end: only the 30 events below e2030 may go.
        await store.loadNewerPage(keepingThrough: time(2030))
        #expect(store.items.last?.id == "e2030")
        #expect(store.items.count <= Self.cap)
        #expect(Self.isOneRun(store.items))
        let top = store.items.first?.id
        await store.loadNewerPage(keepingThrough: time(2030))
        #expect(store.items.first?.id == top, "a page came in with no room below the bound")
        // And back to the top: every event once, in order.
        var broken = 0
        while store.newerOnDisk > 0 {
            await store.loadNewerPage()
            if !Self.isOneRun(store.items) { broken += 1 }
        }
        #expect(broken == 0)
        #expect(store.items.first?.id == "e2999")
    }

    /// The source changes an event while it waits on disk above the window (its full reply was read,
    /// say): the change shows when the event comes back.
    @Test func anUpdateToAnEventOnDiskShowsWhenItComesBack() async {
        let store = Self.store(events: 3000)
        defer { store.useSpill(nil) }
        while store.olderOnDisk > 0 { await store.loadOlderPage() }
        var update = FeedSpillTests.item(2990, bytes: Self.bodyBytes)
        update.markdown = "the whole reply"
        store.upsert(update, atTop: false)
        #expect(store.item(id: "e2990") == nil)
        #expect(store.unseenNewIDs.isEmpty, "an update to an old event counted as new")
        while store.newerOnDisk > 0 { await store.loadNewerPage() }
        #expect(store.item(id: "e2990")?.markdown == "the whole reply")
        #expect(Self.isOneRun(store.items))
    }

    /// An answered ask on disk above the window, re-reported raw by the Mac (open again, so it comes
    /// into memory at once), then answered again (so it leaves as a stray): when its page comes back,
    /// the disk copy and the stray are one event, the newer copy.
    @Test func anEventOnDiskAndAStrayComeBackOnce() async {
        let store = Self.store(events: 3000, ask: 2950)
        defer { store.useSpill(nil) }
        store.resolveElsewhere("e2950", text: "Answered")
        while store.olderOnDisk > 0 { await store.loadOlderPage() }
        #expect(store.item(id: "e2950") == nil)
        store.mergeHistory([FeedSpillTests.item(2950, ask: true, bytes: Self.bodyBytes)])
        #expect(store.item(id: "e2950") != nil, "the open ask did not come into memory")
        store.resolveElsewhere("e2950", text: "Answered again")
        store.mergeHistory([FeedSpillTests.item(10, bytes: Self.bodyBytes)])
        #expect(store.item(id: "e2950") == nil, "the answered ask stayed on top of the deep window")
        var twice = 0
        while store.newerOnDisk > 0 {
            await store.loadNewerPage()
            if store.items.count(where: { $0.id == "e2950" }) > 1 { twice += 1 }
        }
        #expect(twice == 0, "e2950 was held twice")
        #expect(store.item(id: "e2950")?.resolution == "Answered again")
        #expect(Set(store.items.map(\.id)).count == store.items.count)
    }

    /// An open ask never leaves memory as the window slides past it either way, and is never held twice.
    @Test func anOpenAskStaysInMemoryAsTheWindowSlides() async {
        let store = Self.store(events: 3000, ask: 2500)
        defer { store.useSpill(nil) }
        #expect(store.needsYouIDs == ["e2500"])
        var lost = 0, over = 0
        while store.olderOnDisk > 0 {
            await store.loadOlderPage()
            if store.item(id: "e2500") == nil { lost += 1 }
            if store.items.count > Self.cap + 1 { over += 1 }
        }
        while store.newerOnDisk > 0 {
            await store.loadNewerPage()
            if store.item(id: "e2500") == nil { lost += 1 }
            if store.items.count > Self.cap + 1 { over += 1 }
            if store.items.filter({ $0.id == "e2500" }).count > 1 { lost += 100 }
        }
        #expect(lost == 0)
        #expect(over == 0)
        #expect(store.needsYouIDs == ["e2500"])
        #expect(store.items.first?.id == "e2999")
    }

    /// Open asks that come while the reader is deep never leave memory (shipped kept every one), and
    /// each takes the place of the window's oldest other row: the Feed holds no more than the cap, and
    /// the rows that made room go to disk below and come back as the reader reads on, none lost.
    @Test func openAsksArrivingWhileDeepStayAndTheCapHolds() async {
        let total = 3000
        let store = Self.store(events: total)
        defer { store.useSpill(nil) }
        for _ in 0..<6 { await store.loadOlderPage() }
        #expect(store.newerOnDisk > 0)
        #expect(store.rowsHeld() == Self.cap, "the deep Feed holds \(store.rowsHeld()) rows before the asks")
        let before = Set(store.items.map(\.id))
        let asks = (total..<(total + 5)).map { FeedSpillTests.item($0, ask: true) }
        for ask in asks { store.insert(ask, atTop: true) }
        let askIDs = Set(asks.map(\.id))
        #expect(store.needsYouIDs == askIDs, "open asks in memory: \(store.needsYouIDs.sorted())")
        #expect(store.rowsHeld() <= Self.cap, "the Feed holds \(store.rowsHeld()) rows with \(asks.count) asks")
        // Room made at the window's end: its oldest rows, as many as the asks.
        let left = before.subtracting(store.items.map(\.id))
        let oldest = before.compactMap(Self.number).sorted().prefix(asks.count).map { "e\($0)" }
        #expect(left == Set(oldest), "the rows that made room: \(left.sorted()), the window's oldest \(oldest)")
        var seen = Set(store.items.map(\.id)), over = 0, lost = 0
        while store.olderOnDisk > 0 {
            await store.loadOlderPage()
            seen.formUnion(store.items.map(\.id))
            if store.rowsHeld() > Self.cap { over += 1 }
            if !askIDs.isSubset(of: store.needsYouIDs) { lost += 1 }
        }
        #expect(over == 0, "\(over) pages left more than the cap in memory")
        #expect(lost == 0, "an open ask left memory on \(lost) pages")
        #expect(left.isSubset(of: seen), "rows that made room never came back: \(left.subtracting(seen).sorted())")
        #expect(store.items.last?.id == "e0")
    }

    /// While the reader is deep the archive saves exactly what the shipped Feed saved holding every
    /// event in memory: its newest `FeedArchive.limit` saved kinds (no asks), done rows marked done,
    /// live events that came meanwhile, reads and the Mac's newer copies; so a relaunch opens as it did.
    @Test func theArchiveKeepsTheNewestWhileDeep() async {
        let count = 3000
        func event(_ index: Int) -> FeedItem { FeedSpillTests.item(index, ask: index % 13 == 0, bytes: Self.bodyBytes) }
        let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        store.useSpill(FeedSpillTests.spill())
        defer { store.useSpill(nil) }
        for start in stride(from: 0, to: count, by: 500) { store.mergeHistory((start..<start + 500).map(event)) }
        // The shipped Feed: every event in memory, the same things done to them.
        var shipped = (0..<count).reversed().map(event)
        func change(_ id: String, _ change: (inout FeedItem) -> Void) {
            if let index = shipped.firstIndex(where: { $0.id == id }) { change(&shipped[index]) }
        }
        store.markDone("e2990")
        change("e2990") { $0.isDone = true; $0.isRead = true }
        var heads = 0
        store.onHeadChange = { heads += 1 }
        for _ in 0..<6 { await store.loadOlderPage() }
        #expect(store.newerOnDisk > 0)
        for index in count..<(count + 10) {
            store.insert(FeedSpillTests.item(index), atTop: true)
            shipped.insert(FeedSpillTests.item(index), at: 0)
        }
        #expect(heads == 10, "the archive was not told of \(10 - heads) arrivals while deep")
        store.insert(FeedSpillTests.item(count + 10, ask: true), atTop: true)
        shipped.insert(FeedSpillTests.item(count + 10, ask: true), at: 0)
        store.markRead(["e2995"])
        change("e2995") { $0.isRead = true }
        var update = event(2980)
        update.markdown = "the Mac's newer copy"
        store.mergeHistory([update])
        change("e2980") { $0.markdown = "the Mac's newer copy" }

        func saved(_ rows: [FeedItem]) -> [FeedItem] {
            let archive = FeedArchive(url: FileManager.default.temporaryDirectory.appending(path: "feed-archive-\(UUID().uuidString).json"))
            defer { archive.remove() }
            archive.save(rows)
            return archive.load()
        }
        let expected = saved(shipped)
        #expect(expected.count == FeedArchive.limit)
        #expect(saved(store.newestRows) == expected)
        #expect(store.rowsHeld() <= Self.cap)
    }

    /// A full reply read for a card that is on disk below the window (the reader scrolled back up
    /// past it): it comes back with the reply, as if it had stayed in memory.
    @Test func aFullReplyReadWhileOnDiskBelowComesBackWithTheRow() async {
        let store = Self.store(events: 3000)
        defer { store.useSpill(nil) }
        #expect(store.item(id: "e2400") == nil)
        var update = FeedSpillTests.item(2400, bytes: Self.bodyBytes)
        update.markdown = "the whole reply"
        #expect(store.updateAway(update), "the store did not take the reply for a row on disk")
        while store.item(id: "e2400") == nil, store.olderOnDisk > 0 { await store.loadOlderPage() }
        #expect(store.item(id: "e2400")?.markdown == "the whole reply")
        #expect(!store.updateAway(FeedSpillTests.item(99_999)), "a reply for an event the Feed never held was kept")
    }

    /// `count` events; those `fails` picks fail (the `.errors` filter), the rest finish (`.finished`).
    static func mixed(_ count: Int, fails: (Int) -> Bool) -> FeedStore {
        let store = FeedStore(items: [], memoryPressure: MemoryPressure(observesSystem: false))
        store.useSpill(FeedSpillTests.spill())
        for start in stride(from: 0, to: count, by: 500) {
            store.mergeHistory((start..<min(count, start + 500)).map { index in
                var item = FeedSpillTests.item(index, bytes: 64)
                if fails(index) { item.kind = .failed }
                return item
            })
        }
        return store
    }

    /// Nine in ten matching `.finished`: every tenth event fails.
    static func mostlyMatching(_ count: Int) -> FeedStore { mixed(count) { $0 % 10 == 0 } }

    /// What the list asks for as the filtered Feed's last rows show (`requestEdgePages`), the reader
    /// on its last rows: a page that fits, else a slide keeping `reach` rows above the reader, else a
    /// scan. False once nothing more comes.
    static func readFilteredEnd(_ store: FeedStore, reach: Int = 305) async -> Bool {
        func state() -> [Int] { [store.olderOnDisk, store.items.count, store.visibleItems.count, store.filteredDepth] }
        let before = state()
        let rows = store.visibleItems
        let reader = max(0, rows.count - 5)
        if store.olderPageFits {
            await store.loadOlderPage()
        } else if reader - reach >= 0 {
            await store.loadOlderPage(keepingFrom: rows[reader - reach].createdAt)
        }
        if state() == before { await store.scanOlderPage() }
        return state() != before
    }

    /// A filter most events match, read to its end and back as the list reads it (a page as the last
    /// rows show; the reader's rows and `reach` rows past them never leave): it shows what the shipped
    /// Feed showed, every match among the newest `filteredReachLimit` events, each once and in order,
    /// while it holds at most the cap; back at its top it shows the newest again.
    @Test func aFilterMostEventsMatchReadsAsFarAsShippedWithinTheCap() async {
        let count = 5000, reach = 305
        let store = Self.mostlyMatching(count)
        defer { store.useSpill(nil) }
        store.filter = .finished
        let failed = Set(stride(from: 0, to: count, by: 10))
        let shipped = Set((count - FeedStore.filteredReachLimit..<count).filter { !failed.contains($0) }.map { "e\($0)" })
        var seen = Set(store.visibleItems.map(\.id)), held = store.rowsHeld(), steps = 0
        // Down: the reader at the list's end.
        while steps < 200 {
            steps += 1
            let rows = store.visibleItems
            let more = await Self.readFilteredEnd(store, reach: reach)
            #expect(Self.isOneRun(store.visibleItems, skipping: failed), "the filtered rows broke at step \(steps)")
            // The reader's rows stay.
            #expect(rows.suffix(5).allSatisfy { row in store.visibleItems.contains { $0.id == row.id } })
            seen.formUnion(store.visibleItems.map(\.id))
            held = max(held, store.rowsHeld())
            if !more { break }
        }
        #expect(store.visibleItems.last?.id == "e\(count - FeedStore.filteredReachLimit + 1)")
        #expect(seen == shipped, "the filter showed \(seen.subtracting(shipped).count) rows shipped did not and missed \(shipped.subtracting(seen).count)")
        #expect(store.newerOnDisk > 0, "the filtered window did not slide")
        // Up: the reader at the window's top.
        steps = 0
        while store.newerOnDisk > 0, steps < 200 {
            steps += 1
            let rows = store.visibleItems
            let last = min(rows.count - 1, 10)
            await store.loadNewerPage(keepingThrough: last + reach < rows.count ? rows[last + reach].createdAt : nil)
            #expect(Self.isOneRun(store.visibleItems, skipping: failed), "the filtered rows broke going up at step \(steps)")
            held = max(held, store.rowsHeld())
        }
        #expect(store.newerOnDisk == 0)
        #expect(store.visibleItems.first?.id == "e\(count - 1)")
        #expect(held <= Self.cap, "a filtered Feed held \(held) rows")
    }

    /// A filter chosen while the reader is deep shows from the Feed's newest at once, as the shipped
    /// one did with every event in memory: the head goes in above the window, then the newest return.
    @Test func aFilterChosenWhileDeepShowsTheNewest() async {
        let store = Self.mostlyMatching(3000)
        defer { store.useSpill(nil) }
        for _ in 0..<6 { await store.loadOlderPage() }
        #expect(store.newerOnDisk > 0)
        store.filter = .finished
        #expect(store.visibleItems.first?.id == "e2999")
        let deadline = Date().addingTimeInterval(10)
        while store.newerOnDisk > 0 || store.isLoadingNewer, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.newerOnDisk == 0)
        #expect(store.visibleItems.first?.id == "e2999")
        #expect(Self.isOneRun(store.visibleItems, skipping: Set(stride(from: 0, to: 3000, by: 10))))
        #expect(store.rowsHeld() <= Self.cap)
    }

    /// A filter with few matches (one event in a hundred fails; 20 of them in the newest 2,000, all on
    /// one screen): the window cannot slide, so the matches further back are read from disk and kept
    /// below it. It shows what the shipped Feed showed, every match among the newest
    /// `filteredReachLimit` events, while it holds at most the cap; the filter cleared, the Feed is
    /// one run from its newest again and every event is still on disk, once.
    @Test func aFilterWithFewMatchesShowsWhatShippedShowedWithinTheCap() async {
        let count = 3000
        let fails = { (index: Int) in index % 100 == 7 }
        let store = Self.mixed(count, fails: fails)
        defer { store.useSpill(nil) }
        store.filter = .errors
        var held = store.rowsHeld(), steps = 0
        while steps < 300, await Self.readFilteredEnd(store) {
            steps += 1
            held = max(held, store.rowsHeld())
        }
        let shipped = (count - FeedStore.filteredReachLimit..<count).reversed().filter(fails).map { "e\($0)" }
        #expect(store.visibleItems.map(\.id) == shipped)
        #expect(held <= Self.cap, "a filtered Feed held \(held) rows")
        #expect(!store.scannedIDs.isEmpty, "the filter read no match past the window")

        store.filter = .all
        #expect(store.scannedIDs.isEmpty)
        #expect(Self.isOneRun(store.items))
        #expect(store.items.first?.id == "e\(count - 1)")
        var seen = Set(store.items.map(\.id))
        steps = 0
        while store.olderOnDisk > 0, steps < 300 {
            steps += 1
            await store.loadOlderPage()
            #expect(Self.isOneRun(store.items), "the Feed broke at step \(steps)")
            seen.formUnion(store.items.map(\.id))
        }
        #expect(seen.count == count)
    }

    /// A filter that matches nothing reads as far back as the shipped one did and shows no row
    /// ("No matching events"), within the cap.
    @Test func aFilterWithNoMatchReadsAsFarAsShippedAndShowsNone() async {
        let store = Self.mixed(3000) { _ in false }
        defer { store.useSpill(nil) }
        store.filter = .errors
        var held = store.rowsHeld(), steps = 0
        while steps < 300, await Self.readFilteredEnd(store) {
            steps += 1
            held = max(held, store.rowsHeld())
        }
        #expect(store.visibleItems.isEmpty)
        #expect(store.filteredDepth == FeedStore.filteredReachLimit)
        #expect(held <= Self.cap)
    }
}
