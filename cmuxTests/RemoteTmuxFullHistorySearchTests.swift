import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The find bar's "search full tmux history" action on a mirrored pane.
@MainActor
@Suite struct RemoteTmuxFullHistorySearchTests {
    @Test func aLoadedHistoryRunsTheSearchAgain() async {
        var reruns = 0
        let search = RemoteTmuxFullHistorySearch(
            reseed: { .loaded(historyRows: 48_000, truncated: false) },
            rerunSearch: { reruns += 1 }
        )

        #expect(search.state == .notLoaded)
        let loaded = await search.load()

        #expect(loaded)
        #expect(search.state == .loaded(historyRows: 48_000, truncated: false))
        #expect(reruns == 1)
    }

    @Test func aFailedLoadCanBeRetriedAndDoesNotRerunTheSearch() async {
        var outcomes: [RemoteTmuxFullHistorySeedOutcome] = [.failed, .loaded(historyRows: 10, truncated: true)]
        var reruns = 0
        let search = RemoteTmuxFullHistorySearch(
            reseed: { outcomes.removeFirst() },
            rerunSearch: { reruns += 1 }
        )

        #expect(await search.load() == false)
        #expect(search.state == .failed)
        #expect(reruns == 0)

        #expect(await search.load())
        #expect(search.state == .loaded(historyRows: 10, truncated: true))
        #expect(reruns == 1)
    }

    @Test func anAlternateScreenPaneReportsWhyNothingLoaded() async {
        let search = RemoteTmuxFullHistorySearch(
            reseed: { .alternateScreen },
            rerunSearch: { Issue.record("nothing new to search") }
        )

        #expect(await search.load() == false)
        #expect(search.state == .alternateScreen)
    }

    @Test func theButtonShowsAPartialLoadApartFromAWholeOne() {
        let whole = SurfaceSearchFullHistoryButton.symbolName(for: .loaded(historyRows: 9, truncated: false))
        let partial = SurfaceSearchFullHistoryButton.symbolName(for: .loaded(historyRows: 9, truncated: true))
        #expect(partial != whole)
        #expect(partial != SurfaceSearchFullHistoryButton.symbolName(for: .failed))
    }

    @Test func anotherSeedOfThePaneForgetsAFinishedLoad() async {
        let search = RemoteTmuxFullHistorySearch(
            reseed: { .loaded(historyRows: 9, truncated: false) },
            rerunSearch: {}
        )
        #expect(await search.load())

        // A reconnect painted the newest rows over the loaded history.
        search.historyWasReseeded()

        #expect(search.state == .notLoaded)
    }

    /// A reseed reported before the load's own rows paint changes nothing: those rows paint
    /// over it. RemoteTmuxFullHistoryLoadStateTests routes a load's own seed through the mirror.
    @Test func aReseedBeforeTheLoadsRowsPaintKeepsTheLoadRunning() async {
        var search: RemoteTmuxFullHistorySearch? = nil
        var stateAfterReseed: RemoteTmuxFullHistorySearch.State?
        search = RemoteTmuxFullHistorySearch(
            reseed: {
                // A reconnect repaints the pane while the load's captures are still in tmux.
                search?.historyWasReseeded()
                stateAfterReseed = search?.state
                return .loaded(historyRows: 9, truncated: false)
            },
            rerunSearch: {}
        )

        #expect(await search?.load() == true)
        // Still loading in between, so the button keeps its spinner and a second click
        // cannot start a second load.
        #expect(stateAfterReseed == .loading)
        #expect(search?.state == .loaded(historyRows: 9, truncated: false))
    }

    @Test(.timeLimit(.minutes(1))) func aSecondRequestWhileLoadingDoesNotFetchTwice() async {
        var fetches = 0
        var release: CheckedContinuation<Void, Never>?
        let (started, startedContinuation) = AsyncStream<Void>.makeStream()
        let search = RemoteTmuxFullHistorySearch(
            reseed: {
                fetches += 1
                await withCheckedContinuation {
                    release = $0
                    startedContinuation.yield()
                }
                return .loaded(historyRows: 1, truncated: false)
            },
            rerunSearch: {}
        )

        let first = Task { await search.load() }
        for await _ in started { break }
        #expect(search.state == .loading)
        #expect(await search.load() == false)
        release?.resume()

        #expect(await first.value)
        #expect(fetches == 1)
    }
}
