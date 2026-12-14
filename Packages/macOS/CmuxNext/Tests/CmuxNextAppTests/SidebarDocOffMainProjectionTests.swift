import Foundation
@testable import CmuxNextSidebar
import Testing

/// Leo, 2026-11-30: "i am just beachballing so insanely hard right now". His app's stalls showed the sidebar
/// document's projection (`SidebarMirror.projection`: the reducer's Rust call, its JSON and the models) on the main
/// thread for 96-122 ms each, once per document or live-set change. `showOffMain` makes it off the main thread and
/// only installs it there; what it shows equals the projection the main thread would have made.
@MainActor @Suite(.serialized) struct SidebarDocOffMainProjectionTests {
    typealias Fixture = SidebarDocReorderProjectionCostTests

    static var made: Int { SidebarMirror.calls["project"] ?? 0 }
    static var madeOnMain: Int { SidebarMirror.calls["project_main"] ?? 0 }

    @Test func theFollowedShowMakesTheProjectionOffTheMainThread() async throws {
        let store = try await Fixture.loaded()
        let live = Fixture.placed.map(Fixture.ref)
        let (before, beforeMain) = (Self.made, Self.madeOnMain)
        await store.showOffMain(live: live)
        #expect(Self.made == before + 1, "the show made no projection, or more than one")
        #expect(Self.madeOnMain == beforeMain, "the projection was made on the main thread")
        let shown = try #require(store.shown, "the store shows no projection")
        #expect(shown.machines[Fixture.session]?.count == Fixture.loose + Fixture.groups)
        #expect(store.shownVersion == store.version)
        Fixture.expectMatchesFreshProjection(store, live: live, "after an off-main show")
    }

    @Test func aLiveSetChangeIsShownFromAProjectionMadeOffTheMainThread() async throws {
        let store = try await Fixture.loaded()
        var live = Fixture.placed.map(Fixture.ref)
        await store.showOffMain(live: live)
        live.removeLast(45) // the last group's workspaces close
        let beforeMain = Self.madeOnMain
        await store.showOffMain(live: live)
        #expect(Self.madeOnMain == beforeMain, "the projection was made on the main thread")
        Fixture.expectMatchesFreshProjection(store, live: live, "after a live-set change")
    }

    @Test func anAnsweredShowMakesNoProjection() async throws {
        let store = try await Fixture.loaded()
        let live = Fixture.placed.map(Fixture.ref)
        await store.showOffMain(live: live)
        let before = Self.made
        await store.showOffMain(live: live)
        #expect(Self.made == before, "the same document and live set made the projection again")
    }
}
