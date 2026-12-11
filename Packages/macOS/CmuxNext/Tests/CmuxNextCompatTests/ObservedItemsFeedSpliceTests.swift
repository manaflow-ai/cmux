import CmuxNextCompat
import Observation
import Testing

/// Cmd-N at 1,500 workspaces (cmdn-instant): each workspace feed (``ObservedItemsFeed``: the New Tab page's places,
/// the agent glow, the clipboard terminals, keep-awake, the browser host's tabs, the Chief's agents) passed over all
/// 1,500 listed workspaces after the one insert, in the main-actor jobs between the new row's draw and the commit that
/// shows it. A list change that inserts or removes a few models visits those models only: the count of listed models
/// a change visits (``ObservationWork``) does not grow with the list.
@MainActor
@Suite struct ObservedItemsFeedSpliceTests {
    @MainActor @Observable final class Place {
        let id: String
        var title: String
        init(_ id: String) {
            self.id = id
            title = id
        }
    }

    @MainActor @Observable final class Places {
        var list: [Place]
        init(_ count: Int) { list = (0..<count).map { Place("w\($0)") } }
    }

    @MainActor final class Seen {
        var all: [[String]] = []
        var changes = 0
    }

    /// Yields until `done` holds (bounded): the feed's observations run on later main-actor turns.
    private func settle(turns: Int = 4_000, _ done: () -> Bool) async {
        for _ in 0..<turns where !done() {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    private func start(_ places: Places, _ seen: Seen, _ work: ObservationWork) -> ObservedItemsFeed<Place, String> {
        let feed = ObservedItemsFeed<Place, String>(
            list: { places.list }, id: { $0.id }, item: { $0.title }, changed: { seen.changes += 1 },
            update: { update in
                if case let .items(items) = update { seen.all.append(items) }
            })
        ObservationWork.$current.withValue(work) { feed.start() }
        return feed
    }

    @Test(arguments: [0, 750, 1_500])
    func oneInsertVisitsOnlyTheNewModel(at index: Int) async {
        let places = Places(1_500)
        let seen = Seen()
        let work = ObservationWork()
        let feed = start(places, seen, work)
        defer { feed.stop() }
        await settle { seen.all.count == 1 }
        #expect(seen.all.last?.count == 1_500)

        work.reset()
        places.list.insert(Place("new"), at: index)
        await settle { seen.changes == 1 }
        #expect(seen.changes == 1)
        #expect(seen.all.last == places.list.map(\.title))
        let visited = work.byStep["ObservedItems.list", default: 0]
        #expect(visited <= 4, "one insert into 1,500 visited \(visited) listed models")
    }

    @Test func oneRemoveVisitsOnlyTheRemovedModelAndLaterChangesLandInTheirPlace() async {
        let places = Places(1_500)
        let seen = Seen()
        let work = ObservationWork()
        let feed = start(places, seen, work)
        defer { feed.stop() }
        await settle { seen.all.count == 1 }

        work.reset()
        places.list.remove(at: 10)
        await settle { seen.changes == 1 }
        #expect(seen.all.last == places.list.map(\.title))
        let visited = work.byStep["ObservedItems.list", default: 0]
        #expect(visited <= 4, "one remove from 1,500 visited \(visited) listed models")

        // A model past the removed one changes: its item lands in its new place.
        places.list[500].title = "renamed"
        await settle { seen.changes == 2 }
        #expect(feed.observedItems == places.list.map(\.title))

        // The removed model no longer wakes the feed.
        places.list.insert(Place("new"), at: 0)
        await settle { seen.changes == 3 }
        #expect(feed.observedItems == places.list.map(\.title))
        places.list[1].title = "renamed too"
        await settle { seen.changes == 4 }
        #expect(feed.observedItems == places.list.map(\.title))
    }

    @Test func aReorderOrALargeChangeStillGivesTheListsItems() async {
        let places = Places(40)
        let seen = Seen()
        let work = ObservationWork()
        let feed = start(places, seen, work)
        defer { feed.stop() }
        await settle { seen.all.count == 1 }

        places.list.reverse()
        await settle { seen.changes == 1 }
        #expect(feed.observedItems == places.list.map(\.title))

        places.list.removeFirst(20)
        await settle { seen.changes == 2 }
        #expect(feed.observedItems == places.list.map(\.title))

        // The same id under a new model is a new model: its item is mapped again.
        let id = places.list[3].id
        let replacement = Place(id)
        replacement.title = "replacement"
        places.list[3] = replacement
        await settle { seen.changes == 3 }
        #expect(feed.observedItems == places.list.map(\.title))
    }
}
