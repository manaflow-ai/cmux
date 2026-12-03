import Testing
@testable import CmuxCore

@Suite struct CoreTests {
    @Test func initialsUseTwoWordsThenEmail() {
        #expect(Account(id: "1", name: "Aziz Albahar", email: "a@b.c").initials == "AA")
        #expect(Account(id: "1", name: "", email: "zed@b.c").initials == "Z")
    }

    @Test func loadableMapsOnlyLoaded() {
        #expect(Loadable.loaded(2).map { $0 * 2 } == .loaded(4))
        #expect(Loadable<Int>.failed("x").map { $0 * 2 } == .failed("x"))
        #expect(Loadable<Int>.loading.isLoading)
    }

    @Test func fetchingReportsFailure() async {
        struct Boom: Error {}
        let state = await Loadable<Int>.fetching { throw Boom() }
        guard case .failed = state else {
            Issue.record("expected a failure")
            return
        }
    }

    @Test func sampleFeedKeepsReadMarks() async throws {
        let feed = Dependencies.sample(delay: .zero).feed
        try await feed.markRead("f1", true)
        let items = try await feed.list()
        #expect(items.first { $0.id == "f1" }?.isRead == true)
    }
}
