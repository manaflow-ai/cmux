import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextUpdatedCard
import CmuxNextUpdater
import Testing

/// Lawrence 2026-12: the "Updated to Nightly" card and its hover notes are native again (no React in small
/// things like popovers). Leo: the React card's CSS glass never lined up with the Swift glass under it; the
/// native card paints none, so the host's one glass is its glass, at rest too.
@MainActor
@Suite(.serialized)
struct UpdatedCardNativeTests {
    static func highlights() -> UpdateHighlights {
        UpdateHighlights(version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100", fromBuild: "100",
                         notes: ReleaseNotes.debugFake(version: "1.0.0-nightly.200", changes: 7), appcast: nil)
    }

    /// Debug Settings `sidebar.updatedCard.native` set for the test's span (on by default; nil is the default).
    static func native(_ on: Bool?) { TunableStore.shared.set(ThemeDecorations.nativeUpdatedCard.key, on.map(TunableValue.bool)) }

    @Test func theCardIsNativeByDefault() {
        _ = NSApplication.shared
        Self.native(nil)
        let surfaces = UpdateSurfaceIslands(services: AppServices(environment: AppEnvironment.current([:])))
        let card = surfaces.island(.updated)
        defer { card.close() }
        #expect(card is UpdatedCardIsland, "on by default: the native card")
    }

    @Test func theCardIsThePageWhenTheNativeLookIsOff() {
        _ = NSApplication.shared
        Self.native(false)
        defer { Self.native(nil) }
        let surfaces = UpdateSurfaceIslands(services: AppServices(environment: AppEnvironment.current([:])))
        let card = surfaces.island(.updated)
        defer { card.close() }
        #expect(card is UpdateSurfaceIsland, "the kill switch brings back the page's card")
    }

    @Test func theSurfacesForTheUpdatedCardAndItsNotesAreNative() {
        _ = NSApplication.shared
        Self.native(true)
        defer { Self.native(nil) }
        let services = AppServices(environment: AppEnvironment.current([:]))
        let surfaces = UpdateSurfaceIslands(services: services)
        let card = surfaces.island(.updated), notes = surfaces.island(.updatedNotes)
        defer { card.close(); notes.close() }
        #expect(card is UpdatedCardIsland)
        #expect(notes is UpdatedNotesIsland)
        #expect(!card.paintsOwnGlass && !notes.paintsOwnGlass)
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
    }

    @Test func theNotesListTheTopChangesAndSayHowManyMore() throws {
        let text = UpdatedCardText(Self.highlights(), background: false)
        let notes = UpdatedNotesView(frame: NSRect(x: 0, y: 0, width: 300, height: 400))
        notes.text = text
        #expect(notes.subviews.compactMap { $0 as? UpdatedNotesRow }.count == min(text.changes.count, UpdateHighlights.shownItems))
        #expect((text.more(past: UpdateHighlights.shownItems) != nil) == (text.changes.count > UpdateHighlights.shownItems))
        #expect(notes.fittingHeight(width: 300) > 0)
    }

    /// The resting native card shows the host's glass (the composer's, ``SidebarUpdatedCardHost/glass``) as
    /// its own, the same frame: one glass, so its edge is the Swift glass's edge.
    @Test func aNativeCardRestsOnTheHostsGlass() throws {
        _ = NSApplication.shared
        Self.native(true)
        defer { Self.native(nil) }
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
    /// nightlies too), as the React card did, not "What's new in this build".
    @Test func theSpansNotesLeadTheChangeLine() {
        let changelog = UpdateHighlights.Changelog(from: "1.0.0-nightly.100", to: "1.0.0-nightly.200")
        let index = [ReleaseNotesIndexEntry(build: "300", shortVersion: "1.0.0-nightly.300", date: "", highlights: 0),
                     ReleaseNotesIndexEntry(build: "150", shortVersion: "1.0.0-nightly.150", date: "", highlights: 0),
                     ReleaseNotesIndexEntry(build: "200", shortVersion: "1.0.0-nightly.200", date: "", highlights: 0),
                     ReleaseNotesIndexEntry(build: "100", shortVersion: "1.0.0-nightly.100", date: "", highlights: 0)]
        #expect(UpdatedCardText.spanBuilds(in: index, of: changelog) == ["200", "150"])
        let notes = ReleaseNotes(version: 1, build: "200", shortVersion: "1.0.0-nightly.200", date: "", highlights: [],
                                 changes: [], summary: [.init(group: "fixed", title: "A Finder drop keeps its paths")])
        let text = UpdatedCardText(Self.highlights(), background: false, span: [notes])
        #expect(text.line == "A Finder drop keeps its paths")
        #expect(text.area?.contains("Fixed") == true)
    }

    /// The title has its line to itself (What's New leads the popover): "Updated to 1.2.3" is not cut.
    @Test func theTitleHasItsLineToItself() {
        let view = UpdatedCardView(frame: NSRect(x: 0, y: 0, width: 214, height: 60))
        view.text = UpdatedCardText(Self.highlights(), background: false)
        view.layout()
        let labels = view.subviews.compactMap { $0 as? ThemedLabel }
        #expect(labels.first.map { $0.frame.maxX > view.bounds.width * 0.7 } == true)
    }

    @Test func aDropPastHalfTheRoomMovesTheCardToTheOtherEnd() {
        let rest = SidebarCardPlace(anchor: .bottom, above: 400, below: 0)
        #expect(UpdatedCardView.drop(offset: CGPoint(x: 0, y: -100), place: rest) == .bottom)
        #expect(UpdatedCardView.drop(offset: CGPoint(x: 0, y: -260), place: rest) == .top)
        let top = SidebarCardPlace(anchor: .top, above: 0, below: 400)
        #expect(UpdatedCardView.drop(offset: CGPoint(x: 0, y: 260), place: top) == .bottom)
    }
}
