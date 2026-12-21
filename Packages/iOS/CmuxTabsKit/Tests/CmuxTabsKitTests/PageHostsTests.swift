import Testing
@testable import CmuxTabsKit

/// The page stage's live pages: in the window while in the row, out of it at once when they leave,
/// kept built only while the row may bring them back.
struct PageHostsTests {
    /// The page zooms to the grid: the row drops its neighbours to the active page. They leave the
    /// window in that update, stay built, and come back as they were (no rebuild) on the page.
    @Test func neighboursLeaveTheWindowForTheZoomAndComeBackAsTheyWere() {
        var hosts = PageHosts<String>()
        let onPage = hosts.update(row: ["a", "b", "c"], keep: ["a", "b", "c"])
        #expect(onPage.build == ["a", "b", "c"] && onPage.attach == ["a", "b", "c"])
        let zooming = hosts.update(row: ["b"], keep: ["a", "b", "c"])
        #expect(Set(zooming.detach) == ["a", "c"])
        #expect(zooming.drop.isEmpty && zooming.build.isEmpty && zooming.attach.isEmpty)
        #expect(hosts.attached == ["b"] && hosts.built == ["a", "b", "c"])
        let back = hosts.update(row: ["b", "a"], keep: ["a", "b", "c"])
        #expect(back.build.isEmpty && back.attach == ["a"])
        #expect(hosts.attached == ["a", "b"])
    }

    /// Another tab opened from the grid: the old neighbours are no longer near the active page,
    /// so they are let go; the new page is built.
    @Test func pagesTheRowCannotBringBackAreLetGo() {
        var hosts = PageHosts<String>()
        _ = hosts.update(row: ["a", "b", "c"], keep: ["a", "b", "c"])
        _ = hosts.update(row: ["b"], keep: ["a", "b", "c"])
        let opened = hosts.update(row: ["x"], keep: ["w", "x", "y"])
        #expect(opened.detach == ["b"])
        #expect(Set(opened.drop) == ["a", "b", "c"])
        #expect(opened.build == ["x"] && opened.attach == ["x"])
        #expect(hosts.built == ["x"] && hosts.attached == ["x"])
    }

    /// A page kept unseen while a card lands in its place stays in the window beside the active
    /// one until the landing ends, then goes (it is no neighbour).
    @Test func aPageKeptUnderALandingGoesWhenItEnds() {
        var hosts = PageHosts<String>()
        _ = hosts.update(row: ["old"], keep: [])
        let landing = hosts.update(row: ["new", "old"], keep: [])
        #expect(landing.build == ["new"] && landing.detach.isEmpty)
        let landed = hosts.update(row: ["new"], keep: [])
        #expect(landed.detach == ["old"] && landed.drop == ["old"])
    }

    /// Nothing changes when the row does not.
    @Test func anUnchangedRowChangesNothing() {
        var hosts = PageHosts<String>()
        _ = hosts.update(row: ["a", "b"], keep: ["a", "b"])
        #expect(hosts.update(row: ["a", "b"], keep: ["a", "b"]) == PageHosts<String>.Change())
    }
}
