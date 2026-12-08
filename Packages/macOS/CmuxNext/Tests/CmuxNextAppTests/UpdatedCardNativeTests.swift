import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextUpdatedCard
import CmuxNextUpdater
import Testing

/// The sidebar's "Updated to Nightly" card is a native AppKit view (Leo 2026-12-08: "swift on the updated to in the
/// sidebar"); its two hover popovers stay the changelog page's for now.
@MainActor
@Suite(.serialized)
struct UpdatedCardNativeTests {
    static func highlights() -> UpdateHighlights {
        UpdateHighlights(version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100", fromBuild: "100",
                         notes: ReleaseNotes.debugFake(version: "1.0.0-nightly.200", changes: 7), appcast: nil)
    }

    @Test func theCardIsNativeAndItsPopoversStayPages() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let surfaces = UpdateSurfaceIslands(services: services)
        let card = surfaces.island(.updated)
        let notes = surfaces.island(.updatedNotes)
        let ready = surfaces.island(.ready)
        defer { card.close(); notes.close(); ready.close() }
        #expect(card is UpdatedCardIsland)
        #expect(notes is UpdateSurfaceIsland)
        #expect(ready is UpdateSurfaceIsland)
        #expect(card.paintsOwnGlass, "the card paints the composer's material itself, as the page did")
        #expect(card.contentSettled)
    }

    @Test func theCardSaysTheChannelAndTheTopChange() throws {
        let text = UpdatedCardText(Self.highlights(), background: false)
        #expect(text.name == "Nightly")
        #expect(text.headline.contains("Nightly"))
        #expect(!text.changes.isEmpty)
        let view = UpdatedCardView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        view.text = text
        #expect(view.fittingHeight(width: 240) > 0)
        #expect(view.titleLineMid > 0 && view.titleLineMid < view.fittingHeight(width: 240) / 2)
        #expect(!view.nameRect().isEmpty, "the build's name in the title is the copy target")
    }

    /// The words are drawn into the card's own layer, so its fill must be that layer's background: a filled sublayer
    /// sits over them (the first fleet run showed a dim title and no change line under the 84% fill).
    @Test func nothingFilledCoversTheWords() throws {
        let view = UpdatedCardView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        view.text = UpdatedCardText(Self.highlights(), background: false)
        view.layout()
        #expect(view.layer?.backgroundColor != nil, "the card's fill is its own layer's background")
        let covers = (view.layer?.sublayers ?? []).filter { !$0.isHidden && $0.backgroundColor != nil && $0.mask == nil }
        #expect(covers.isEmpty, "an unmasked filled sublayer would cover the title and change line")
    }

    /// At rest the card is the page's one surface: the host's frost stays hidden (Leo 2026-11-27: "there's a glass
    /// back that shouldnt be there") and shows only while the card stands over rows.
    @Test func aRestingNativeCardShowsNoSecondGlass() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let card = SidebarUpdatedCard(title: "Updated", whatsNewTitle: "What's New", dismissLabel: "Close")
        let model = SidebarModel(sections: [])
        model.updatedCard = card
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.updateSurfaces = UpdateSurfaceIslands(services: services)
        let host = sidebar.updatedCardView
        host.configure(card)
        defer { host.configure(nil) }
        let island = try #require(host.island as? UpdatedCardIsland)
        #expect(island.paintsOwnGlass)
        #expect(!host.frosts(preview: 0), "no frost under the resting card")
    }

    /// The change line names the update's top change from the notes of the builds it spans (skipped
    /// nightlies too), not "What's new in this build".
    @Test func theSpansNotesLeadTheChangeLine() {
        let changelog = UpdateHighlights.Changelog(from: "1.0.0-nightly.100", to: "1.0.0-nightly.200")
        let index = [ReleaseNotesIndexEntry(build: "300", shortVersion: "1.0.0-nightly.300", date: "", highlights: 0),
                     ReleaseNotesIndexEntry(build: "200", shortVersion: "1.0.0-nightly.200", date: "", highlights: 0),
                     ReleaseNotesIndexEntry(build: "150", shortVersion: "1.0.0-nightly.150", date: "", highlights: 0),
                     ReleaseNotesIndexEntry(build: "100", shortVersion: "1.0.0-nightly.100", date: "", highlights: 0)]
        #expect(UpdatedCardText.spanBuilds(in: index, of: changelog) == ["200", "150"])
        let empty = UpdateHighlights(version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100",
                                     fromBuild: "100", notes: nil, appcast: nil)
        let spanned = UpdatedCardText(empty, background: false,
                                      span: [ReleaseNotes.debugFake(version: "1.0.0-nightly.200", changes: 2)])
        #expect(spanned.area != nil)
        #expect(!spanned.changes.isEmpty)
        #expect(UpdatedCardText.cardVersion("1.0.0-nightly.3845050428001") == "nightly 3845050")
        #expect(UpdatedCardText.cardVersion("1.2.3") == "1.2.3")
    }
}
