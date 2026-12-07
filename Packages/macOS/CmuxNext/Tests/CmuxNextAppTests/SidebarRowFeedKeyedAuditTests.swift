import CmuxNextCompat
import CmuxNextSidebar
import Testing

/// The edges of a keyed row feed (`SidebarRowFeed.hears`) that a missed publisher or a slow path would hide:
/// when the audit counts a miss and when it must not, that a name maps exactly the rows it names, that a workspace's
/// listing rule follows names too (no observation a workspace), and that a feed stops hearing when its window goes.
/// Counts of work only; a frame runs when the test runs it.
@MainActor @Suite struct SidebarRowFeedKeyedAuditTests {
    typealias Fixture = SidebarRowFeedKeyedTests.Fixture

    // MARK: A write and its name in different frames

    /// A writer that reports a frame late: the audited row showed the write a frame before the name. Not audited the
    /// row is current one frame late, never stale, so it is no miss.
    @Test func aNameOneFrameAfterItsWriteIsNoMiss() {
        let fixture = Fixture(audits: true), a = Fixture.space("a"), written = a[11]
        fixture.show(a)
        fixture.settle()
        #expect(fixture.mapped { fixture.source.cell(written).title = "written" } == [written: 1])
        let late = fixture.mapped { fixture.changes.changed(written.rawValue) }
        #expect(late == [written: 1], "the late name maps its row, as it does with no audit")
        #expect(fixture.patches.map(\.title) == ["written shared 0"], "the late name's map gave the same row")
        fixture.expectNoMisses()
    }

    /// Two frames with no name: the row would have been stale for as long, and it is a miss; a name after that does
    /// not take it back.
    @Test func aNameTwoFramesAfterItsWriteIsAMiss() {
        let fixture = Fixture(audits: true), a = Fixture.space("a"), written = a[11]
        fixture.show(a)
        fixture.settle()
        fixture.mapped { fixture.source.cell(written).title = "written" }
        fixture.frame()
        #expect(fixture.feed.keyMisses == [written: 1] && fixture.pending == 0)
        fixture.mapped { fixture.changes.changed(written.rawValue) }
        fixture.settle()
        #expect(fixture.feed.keyMisses == [written: 1] && fixture.missed == [written])
    }

    /// The name a frame BEFORE the write: the name's map read the old value, and nothing names the row after the
    /// write. Not audited that row stays stale, so the audit counts it.
    @Test func aNameAFrameBeforeItsWriteIsAMiss() {
        let fixture = Fixture(audits: true), keyed = Fixture(audits: false), a = Fixture.space("a"), written = a[11]
        for fixture in [fixture, keyed] {
            fixture.show(a)
            fixture.settle()
            #expect(fixture.mapped { fixture.changes.changed(written.rawValue) } == [written: 1])
            fixture.source.cell(written).title = "written"
            fixture.settle()
        }
        #expect(fixture.feed.keyMisses == [written: 1], "misses: \(fixture.feed.keyMisses.count)")
        #expect(keyed.patches.isEmpty && keyed.show(a).first { $0.id == written }?.title != keyed.title(written), "not audited, the row is stale: the miss is real")
    }

    /// A row written with no name while its space is hidden: nothing maps a parked row, so the audit sees it when
    /// its space shows. Not audited that row shows its old content then.
    @Test func aRowWrittenUnnamedWhileParkedIsAMissWhenItsSpaceShows() {
        let fixture = Fixture(audits: true), keyed = Fixture(audits: false), a = Fixture.space("a", 20), b = Fixture.space("b", 20)
        for fixture in [fixture, keyed] {
            fixture.show(a)
            fixture.show(b)
            fixture.settle()
            fixture.source.cell(a[5]).title = "written"
            fixture.settle()
        }
        #expect(fixture.feed.keyMisses.isEmpty, "a parked row nobody draws was judged before its space showed")
        #expect(fixture.show(a).first { $0.id == a[5] }?.title == "written shared 0")
        fixture.settle()
        #expect(fixture.feed.keyMisses == [a[5]: 1] && fixture.missed == [a[5]])
        #expect(keyed.show(a).first { $0.id == a[5] }?.title == "title a5 shared 0", "not audited, the row is stale: the miss is real")
    }

    /// The audit switched on in a feed that runs (a bench build), and off again.
    @Test func theAuditSwitchesOnAndOffInARunningFeed() {
        let fixture = Fixture(audits: false), a = Fixture.space("a", 50), written = a[3]
        fixture.show(a)
        fixture.settle()
        #expect(!fixture.feed.audits)
        let on = fixture.mapped { fixture.feed.audit(true) }
        #expect(on.count == a.count && on.values.allSatisfy { $0 == 1 } && fixture.feed.audits, "switching the audit on maps each row once, to observe it")
        fixture.mapped { fixture.source.cell(written).title = "written" }
        fixture.settle()
        #expect(fixture.feed.keyMisses == [written: 1])
        let off = fixture.mapped { fixture.feed.audit(false) }
        #expect(off.count == a.count && off.values.allSatisfy { $0 == 1 } && !fixture.feed.audits)
        let unnamed = fixture.mapped { fixture.source.cell(written).title = "again" }
        #expect(unnamed.isEmpty && fixture.pending == 0 && fixture.feed.keyMisses.isEmpty, "a feed with the audit off still observes a row")
    }

    /// The audit switched off leaves no observation behind, and at the switch itself: nothing maps a parked row or
    /// runs a parked listing's rule until its space shows, so one left observed would wake the feed for a write
    /// nobody named for as long as its space is hidden. Counts of the feed's own work: a frame it scheduled, a row
    /// it mapped, a rule it ran, a pass it woke (an observation that fires always schedules one of them).
    @Test func theAuditSwitchedOffLeavesNoObservationArmed() {
        let world = Self.world(audits: true), a = world.spaces[0], b = world.spaces[1]
        world.show(1)
        // The pass that first listed space 1 read each new listing's rule once: one named flip there and back fires that.
        for lists in [false, true] {
            world.cell(b[199]).lists = lists
            world.name([b[199]])
            world.quiesce()
        }
        #expect(world.feed.audits && world.pending == 0)
        let heard = world.feed.mapsHeard
        world.feed.audit(false)
        let switched = world.pending
        // Before the switch's own frame, what only a parked row and a parked listing read: no frame maps or runs those.
        world.cell(a[1]).value = 1
        world.cell(a[2]).lists = false
        #expect(world.pending == switched, "a parked row or listing still observed after the switch: \(world.pending - switched) more pieces of work")
        world.quiesce()
        let (maps, rules, wakes, passes) = (world.maps, world.rules, world.wakes, world.passes)
        // After it: a shown and a parked row's value, a shown and a parked listing's answer, the value every row reads.
        world.cell(b[1]).value = 1
        world.cell(b[2]).lists = false
        world.cell(a[3]).value = 1
        world.cell(a[4]).lists = false
        world.shared.value = 1
        #expect(world.pending == 0, "a write nobody named scheduled \(world.pending) pieces of work with the audit off")
        world.quiesce()
        #expect((world.maps, world.rules, world.wakes, world.passes) == (maps, rules, wakes, passes),
                "with the audit off unnamed writes ran \(world.maps - maps) maps and \(world.rules - rules) rules, woke \(world.wakes - wakes) passes")
        #expect(world.feed.mapsHeard == heard, "an observation asked for \(world.feed.mapsHeard - heard) maps after the audit went off")
        #expect(!world.feed.audits && world.feed.keyMisses.isEmpty && world.missed.isEmpty)
    }

    // MARK: Exactly the named rows

    /// Rows a flush mapped, by cause: one per named row the window lists, none for a name it does not hold or a
    /// parked row, every listed row for all; audited, a row only an observation woke is counted apart.
    @Test(arguments: [false, true]) func theFeedCountsRowsMappedByNameAndByObservation(audits: Bool) {
        let fixture = Fixture(audits: audits), a = Fixture.space("a", 300), b = Fixture.space("b", 300)
        fixture.show(a)
        fixture.show(b)
        fixture.settle()
        #expect(fixture.feed.mapsNamed == 0 && fixture.feed.mapsHeard == 0, "a pass's maps are no flush's")
        let named = Array(b.prefix(7))
        let mapped = fixture.mapped {
            for id in named { fixture.source.cell(id).title = "new \(id.rawValue)" }
            fixture.changes.changed(named.map(\.rawValue) + named.prefix(3).map(\.rawValue)) // some twice
            fixture.changes.changed([a[0].rawValue, a[1].rawValue, "nobody"]) // parked, and one no window holds
        }
        #expect(mapped.count == 7 && fixture.feed.mapsNamed == 7 && fixture.feed.mapsHeard == 0, "7 named rows: \(mapped.count) mapped, \(fixture.feed.mapsNamed) counted")
        #expect(fixture.pending == 0, "a name of a parked row scheduled work")
        fixture.mapped { fixture.changes.changedAll("x") }
        #expect(fixture.feed.mapsNamed == 7 + b.count, "all: \(fixture.feed.mapsNamed - 7) rows mapped by a flush for \(b.count) listed")
        // The parked rows that were named map in the pass that lists them: the two named and, after all, every one.
        let before = fixture.mapCount
        fixture.show(a)
        #expect(fixture.mapCount - before == a.count && fixture.feed.mapsNamed == 7 + b.count)
        fixture.expectNoMisses()
        guard audits else { return }
        fixture.mapped { fixture.source.cell(a[9]).title = "unnamed" }
        #expect(fixture.feed.mapsHeard == 1 && fixture.feed.mapsNamed == 7 + b.count)
    }

    /// A name for a parked row marks it and schedules nothing, at any number of parked rows: no sweep of them.
    @Test func aNameForAParkedRowSchedulesNothing() {
        let fixture = Fixture(audits: false), a = Fixture.space("a", 2000), b = Fixture.space("b", 10)
        fixture.show(a)
        fixture.show(b)
        fixture.settle()
        let maps = fixture.mapCount
        for tick in 0..<50 {
            fixture.source.cell(a[tick]).title = "tick"
            fixture.changes.changed(a[tick].rawValue)
        }
        #expect(fixture.pending == 0 && fixture.mapCount == maps, "names of parked rows scheduled \(fixture.pending) pieces of work")
        fixture.show(a)
        #expect(fixture.mapCount == maps + 50, "the pass that lists them mapped \(fixture.mapCount - maps) rows for 50 named")
    }

    // MARK: Hearers

    @Test func aFeedReleasedWithNoResetStopsHearing() {
        let changes = WorkspaceRowChanges()
        var maps = 0
        var feed: SidebarRowFeed? = SidebarRowFeed(schedule: { $0() })
        feed?.hears(changes, audits: false)
        feed?.beginPass(inputs: 0)
        _ = feed?.row(WorkspaceID("a"), machine: .local) {
            maps += 1
            return SidebarWorkspace(id: WorkspaceID("a"), machineID: .local, title: "a")
        }
        _ = feed?.fill([])
        #expect(changes.hearerCount == 1 && maps == 1)
        changes.changed("a")
        #expect(maps == 2, "the feed heard its row's name")
        weak var released = feed
        feed = nil
        #expect(released == nil, "the feed is still held")
        #expect(changes.hearerCount == 0, "a released feed left its hearer behind")
        changes.changed("a")
        changes.changedAll("x")
        #expect(maps == 2)
    }

    @Test func eachFeedHearsUntilItsOwnResetAndHearingAgainMovesIt() {
        let first = WorkspaceRowChanges(), second = WorkspaceRowChanges()
        let one = Fixture(audits: false), a = Fixture.space("a", 5)
        let other = SidebarRowFeed(schedule: { _ in })
        other.hears(one.changes)
        #expect(one.changes.hearerCount == 2)
        other.reset()
        #expect(one.changes.hearerCount == 1)
        one.show(a)
        one.settle()
        #expect(one.mapped { one.changes.changed(a[0].rawValue) } == [a[0]: 1], "another feed's reset stopped this one")
        other.hears(first)
        other.hears(second)
        #expect(first.hearerCount == 0 && second.hearerCount == 1, "a feed that hears other changes stayed with the first")
        other.reset()
        #expect(second.hearerCount == 0)
    }

    // MARK: Listings

    /// A world whose pass observes only the feed's flip counter: one named flip there and back fires what the first
    /// pass read of each new listing's rule.
    static func world(audits: Bool) -> SidebarKeyedWorld {
        let world = SidebarKeyedWorld(spaces: 2, each: 200, audits: audits), warm = world.spaces[0][199]
        for lists in [false, true] {
            world.cell(warm).lists = lists
            world.name([warm])
            world.quiesce()
        }
        return world
    }

    /// Not audited no listing observes anything: a write nobody names runs no rule and wakes no pass; a name runs
    /// its workspace's rule alone, and the pass wakes once for the flips of a frame, not at all for none.
    @Test func aKeyedListingRunsItsRuleForANameAndWakesThePassOnceForAFlip() {
        let world = Self.world(audits: false), a = world.spaces[0]
        var (rules, wakes, passes) = (world.rules, world.wakes, world.passes)
        world.cell(a[3]).lists = false
        #expect(world.pending == 0, "a listing observed its rule's read")
        world.quiesce()
        #expect((world.rules, world.wakes, world.passes) == (rules, wakes, passes), "an unnamed write ran \(world.rules - rules) rules and woke \(world.wakes - wakes) passes")
        #expect(world.order.contains(a[3]), "the stale case: nobody named it")
        // Its name: one rule, the one flip, one pass.
        world.name([a[3]])
        world.quiesce()
        #expect((world.rules - rules, world.wakes - wakes, world.passes - passes) == (1, 1, 1), "one named flip: rules \(world.rules - rules), wakes \(world.wakes - wakes), passes \(world.passes - passes)")
        #expect(world.stale().isEmpty && !world.order.contains(a[3]))
        // A name that flips nothing runs its one rule and wakes no pass.
        (rules, wakes, passes) = (world.rules, world.wakes, world.passes)
        world.name([a[4], a[4], WorkspaceID("nobody")])
        world.quiesce()
        #expect((world.rules - rules, world.wakes - wakes, world.passes - passes) == (1, 0, 0), "one name, no flip: rules \(world.rules - rules), wakes \(world.wakes - wakes)")
        // Three flips in one frame wake the pass once.
        (rules, wakes, passes) = (world.rules, world.wakes, world.passes)
        for id in [a[3], a[5], a[6]] { world.cell(id).lists.toggle() }
        world.name([a[3], a[5], a[6]])
        world.quiesce()
        #expect((world.rules - rules, world.wakes - wakes, world.passes - passes) == (3, 1, 1), "three flips: rules \(world.rules - rules), wakes \(world.wakes - wakes), passes \(world.passes - passes)")
        #expect(world.stale().isEmpty)
        // All: every rule of the shown space once, and no pass when none flips.
        (rules, wakes, passes) = (world.rules, world.wakes, world.passes)
        world.nameAll()
        world.quiesce()
        #expect((world.rules - rules, world.wakes - wakes) == (a.count, 0), "all: rules \(world.rules - rules) for \(a.count) workspaces, wakes \(world.wakes - wakes)")
        #expect(world.feed.keyMisses.isEmpty && world.maps == world.expectedMaps)
    }

    /// A listing of a hidden space: a name marks it, no rule runs for a workspace nobody lists, and the pass that
    /// shows its space gets the new answer.
    @Test(arguments: [false, true]) func aNamedListingOfAHiddenSpaceAnswersWhenItsSpaceShows(audits: Bool) {
        let world = Self.world(audits: audits), a = world.spaces[0]
        world.show(1)
        world.quiesce()
        let (rules, wakes) = (world.rules, world.wakes)
        world.cell(a[7]).lists = false
        world.name([a[7]])
        world.quiesce()
        #expect((world.rules, world.wakes) == (rules, wakes), "a hidden workspace's name ran \(world.rules - rules) rules and woke \(world.wakes - wakes) passes")
        world.show(0)
        world.quiesce()
        #expect(!world.order.contains(a[7]) && world.stale().isEmpty)
        #expect(world.feed.keyMisses.isEmpty && world.maps == world.expectedMaps)
    }

    /// Audited, the listings observe too: a flip no writer named still shows, and is a miss of its workspace; a
    /// named flip is none, and neither is one whose name comes a frame late.
    @Test func anAuditedListingFlippedWithNoNameIsAMiss() {
        let world = Self.world(audits: true), a = world.spaces[0]
        world.cell(a[3]).lists = false
        world.name([a[3]])
        world.quiesce()
        #expect(world.feed.keyMisses.isEmpty && !world.order.contains(a[3]))
        world.cell(a[4]).lists = false
        world.frame() // its rule ran and flipped, with no name yet
        world.name([a[4]])
        world.quiesce()
        #expect(world.feed.keyMisses.isEmpty && world.stale().isEmpty, "a name one frame late was counted: \(world.feed.keyMisses.count)")
        world.cell(a[5]).lists = false
        world.quiesce()
        #expect(world.stale().isEmpty, "the audited window shows the unnamed flip")
        #expect(world.feed.keyMisses == [a[5]: 1] && world.missed == [a[5]] && world.changes.misses == 1)
    }
}
