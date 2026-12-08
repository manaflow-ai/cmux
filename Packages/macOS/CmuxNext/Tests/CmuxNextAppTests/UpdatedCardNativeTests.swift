import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextUpdatedCard
import CmuxNextUpdater
import Testing

/// All three sidebar update surfaces ("Updated to Nightly" card, its hover notes popover, and the
/// staged "Restart to Update" highlights popover) are native AppKit views with zero web views.
@MainActor
@Suite(.serialized)
struct UpdatedCardNativeTests {
    static func highlights() -> UpdateHighlights {
        UpdateHighlights(version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100", fromBuild: "100",
                         notes: ReleaseNotes.debugFake(version: "1.0.0-nightly.200", changes: 7), appcast: nil)
    }

    @Test func allThreeSidebarUpdateSurfacesAreNative() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let surfaces = UpdateSurfaceIslands(services: services)
        let card = surfaces.island(.updated)
        let notes = surfaces.island(.updatedNotes)
        let ready = surfaces.island(.ready)
        defer { card.close(); notes.close(); ready.close() }
        #expect(card is UpdatedCardIsland)
        #expect(notes is UpdatedNotesIsland)
        #expect(ready is UpdateReadyHighlightsIsland)
        #expect(!card.paintsOwnGlass && !notes.paintsOwnGlass && !ready.paintsOwnGlass)
        #expect(card.contentSettled && notes.contentSettled && ready.contentSettled)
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
    }

    @Test func theNotesListTheTopChangesAndSayHowManyMore() throws {
        let text = UpdatedCardText(Self.highlights(), background: false)
        let notes = UpdatedNotesView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        notes.text = text
        #expect(notes.subviews.compactMap { $0 as? UpdatedNotesRow }.count == min(text.changes.count, UpdateHighlights.shownItems))
        #expect((text.more(past: UpdateHighlights.shownItems) != nil) == (text.changes.count > UpdateHighlights.shownItems))
        #expect(notes.fittingHeight(width: 300) > 0)
    }

    @Test func theReadyHighlightsPopoverListsEveryChangeAndFitsWidth() throws {
        let text = UpdatedCardText(Self.highlights(), background: false)
        let view = UpdateReadyHighlightsView(frame: NSRect(x: 0, y: 0, width: 340, height: 400))
        view.text = text
        #expect(view.preferredWidth == UpdateReadyHighlightsView.maxWidth)
        #expect(view.fittingHeight(width: 340) > 0)
        view.layoutSubtreeIfNeeded()
        let briefHighlights = UpdateHighlights(version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100",
                                               fromBuild: "100", notes: nil, appcast: nil)
        view.text = UpdatedCardText(briefHighlights, background: false)
        #expect(view.preferredWidth <= UpdateReadyHighlightsView.maxWidth)
        #expect(view.fittingHeight(width: view.preferredWidth) > 0)
    }

    /// The resting native card shows the host's glass (`SidebarUpdatedCardHost.glass`) as its own,
    /// the same frame: one glass, so its edge is the Swift glass's edge.
    @Test func aNativeCardRestsOnTheHostsGlass() throws {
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
        #expect(!island.paintsOwnGlass)
        #expect(host.frosts(preview: 0), "a native card keeps the host's glass at rest")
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
