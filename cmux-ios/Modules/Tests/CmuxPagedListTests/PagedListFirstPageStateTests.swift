@testable import CmuxPagedList
import Testing

/// Which state a list draws for its first page (docs/paged-list.md, "The first page's states"):
/// the rule is the list's, whoever draws the state.
@Suite struct PagedListFirstPageStateTests {
    private func state(_ phase: PagedListPhase, isEmpty: Bool = true, atEnd: Bool = true, failureShows: Bool = false,
                       lastFailure: String? = nil) -> PagedListFirstPage {
        .resolve(phase: phase, isEmpty: isEmpty, atEnd: atEnd, failureShows: failureShows, lastFailure: lastFailure)
    }

    @Test func rowsWinOverEveryState() {
        #expect(state(.loading, isEmpty: false) == .rows)
        #expect(state(.failed("x"), isEmpty: false, failureShows: true) == .rows)
        #expect(state(.loaded, isEmpty: false) == .rows)
    }

    @Test func loadingNeverShowsEmpty() {
        #expect(state(.loading) == .loading)
        #expect(state(.loaded) == .empty)
        #expect(state(.loaded, atEnd: false) == .rows, "more pages to read: the edge, not the empty state")
    }

    @Test func aShortFailureKeepsTheLoadingState() {
        #expect(state(.failed("No network")) == .loading)
        #expect(state(.failed("No network"), failureShows: true) == .failed("No network"))
    }

    @Test func aShownFailureStaysWhileThePageIsReadAgain() {
        #expect(state(.loading, failureShows: true, lastFailure: "No network") == .failed("No network"))
        #expect(state(.loading, failureShows: false, lastFailure: "No network") == .loading, "a new load after a recovery")
    }
}
