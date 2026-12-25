import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextUpdatedCard
@testable import CmuxNextUpdater
import CryptoKit
import Foundation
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

    @Test func theNativeCardScrollsAllChangesInPlaceThenCollapses() async throws {
        _ = NSApplication.shared
        let restoreLook = try UpdatedCardHoverPreviewTests.useInCardPreview()
        defer { restoreLook() }
        let updater = UpdatedCardCurrentBuildNotesTests.updater { _ in nil }
        var notes = UpdatedCardCurrentBuildNotesTests.notes()
        notes.summary = (1...20).map { .init(group: "new", title: "Sidebar change number \($0)") }
        updater.currentBuildNotes = notes
        let island = UpdatedCardIsland(updater: updater) { false }
        defer { island.close() }
        let width: CGFloat = 212
        let rest = island.contentHeight(width: width)
        island.view.setFrameSize(NSSize(width: width, height: rest))
        island.setPlace(SidebarCardPlace(anchor: .bottom, above: 100, below: 0))
        #expect(island.overlayHeight == 0)
        island.setPointerInside(true)
        let openBy = ContinuousClock.now + DesignSettings.shared.hoverCardDelay + .seconds(2)
        while island.overlayHeight == 0, ContinuousClock.now < openBy {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(island.previewHeight == 100)
        #expect(island.contentHeight == rest)
        island.view.setFrameSize(NSSize(width: width, height: island.overlayHeight))
        island.view.layoutSubtreeIfNeeded()
        let list = try #require(island.view.subviews.compactMap { $0 as? NSScrollView }.first)
        let rows = try #require(list.documentView as? NSTextView)
        #expect(rows.string.contains("Sidebar change number 20"))
        #expect(rows.bounds.height > list.documentVisibleRect.height)
        rows.scrollToEndOfDocument(nil)
        #expect(list.documentVisibleRect.minY > 0)
        #expect(list.documentVisibleRect.maxY >= rows.bounds.maxY - 1)
        island.setPointerInside(false)
        let closeBy = ContinuousClock.now + .seconds(2)
        while island.overlayHeight > 0, ContinuousClock.now < closeBy {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(island.overlayHeight == 0)
        #expect(list.superview == nil)
        #expect(island.contentHeight == rest)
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

    /// The change line is laid out and drawn: it wraps 120 pt wide and draws ink below the title (the
    /// fleet run's card had a blank second row when its text storage was freed under the layout manager).
    @Test func theChangeLineWrapsAndDraws() throws {
        let view = UpdatedCardView(frame: NSRect(x: 0, y: 0, width: 120, height: 60))
        view.appearance = NSAppearance(named: .darkAqua)
        view.text = UpdatedCardText(Self.highlights(), background: false)
        let narrow = view.fittingHeight(width: 120), wide = view.fittingHeight(width: 2000)
        #expect(narrow > wide, "a long change line takes more lines at 120 pt than at 2000 pt")
        view.setFrameSize(NSSize(width: 120, height: narrow))
        view.layout()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        // The note's first line, from below the title's descenders down: some pixel there carries ink.
        let l = view.layout(width: 120)
        let first = try #require(l.noteBaselines.first)
        #expect(l.noteBaselines.count > 1)
        let top = Int(max(first - 4, l.titleBaseline + 4) * CGFloat(rep.pixelsHigh) / view.bounds.height)
        var inked = false
        for y in top..<rep.pixelsHigh where !inked {
            for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.3 { inked = true; break }
        }
        #expect(inked, "the change line draws under the title")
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
        // As the page's compareVersions: a release is newer than its own nightlies, so it leads the span.
        #expect(UpdatedCardText.compare("2.0.0-nightly.9", "2.0.0") < 0)
        #expect(UpdatedCardText.compare("2.0.0", "1.9.9") > 0)
        #expect(UpdatedCardText.compare("2.0.0-nightly.10", "2.0.0-nightly.9") > 0)
        let release = [ReleaseNotesIndexEntry(build: "9", shortVersion: "2.0.0-nightly.9", date: "", highlights: 0),
                       ReleaseNotesIndexEntry(build: "R", shortVersion: "2.0.0", date: "", highlights: 0)]
        #expect(UpdatedCardText.spanBuilds(in: release, of: .init(from: "1.0.0", to: "2.0.0")) == ["R", "9"])
        let empty = UpdateHighlights(version: "1.0.0-nightly.200", build: "200", fromVersion: "1.0.0-nightly.100",
                                     fromBuild: "100", notes: nil, appcast: nil)
        // A change the page's summarizeUpdate leads with (its debugFake titles summarize to no row there either).
        let said = "Chat Detail in Settings changes every open chat"
        let notes = ReleaseNotes(version: 1, build: "200", shortVersion: "1.0.0-nightly.200", date: "", highlights: [],
                                 changes: [said], items: [ReleaseNotes.ChangeItem(title: said, author: "x", pr: 1)],
                                 summary: [ReleaseNotes.SummaryLine(group: "new", title: said)])
        let spanned = UpdatedCardText(empty, background: false, span: [notes], spanLoaded: true)
        #expect(spanned.area != nil)
        #expect(spanned.line == said)
        #expect(!spanned.changes.isEmpty)
        let unread = UpdatedCardText(empty, background: false,
                                     span: [ReleaseNotes.debugFake(version: "1.0.0-nightly.200", changes: 2)], spanLoaded: true)
        #expect(unread.area == nil, "nothing the page would lead with: Maintenance and fixes, as the page says")
        #expect(UpdatedCardText.cardVersion("1.0.0-nightly.3845050428001") == "nightly 3845050")
        #expect(UpdatedCardText.cardVersion("1.2.3") == "1.2.3")
    }

    private actor FetchCounter {
        private(set) var count = 0
        func record() { count += 1 }
    }

    private nonisolated struct SignedFetcher: AppcastFetching {
        let payloads: [String: Data]
        let counter: FetchCounter

        func fetch(_ url: URL) async throws -> Data {
            await counter.record()
            guard let data = payloads[url.lastPathComponent] else { throw URLError(.fileDoesNotExist) }
            return data
        }
    }

    /// A newly opened window's Updated card reuses the span notes already loaded in this process
    /// synchronously on its first frame instead of flashing `"..."` and re-fetching the index.
    @Test func aSecondWindowHydratesSpanNotesSynchronouslyWithoutLoadingDots() async throws {
        let suite = "UpdatedCardNativeTests.spanCache.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let whatsNew = WhatsNewCenter(currentVersion: "1.0.0-nightly.200", defaults: defaults, sources: [])

        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        func sign(_ data: Data) throws -> Data {
            Data(try key.signature(for: data).base64EncodedString().utf8)
        }

        let cacheDir = FileManager.default.temporaryDirectory.appending(path: "cmux-span-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let changelog = UpdateHighlights.Changelog(from: "1.0.0-nightly.100", to: "1.0.0-nightly.200")
        let note = ReleaseNotes(version: 1, build: "200", shortVersion: "1.0.0-nightly.200", date: "2026-12-16",
                                highlights: [], changes: ["Fix sidebar shift"],
                                summary: [ReleaseNotes.SummaryLine(group: "fixed", title: "Fix sidebar shift")])
        let indexJSON = try JSONEncoder().encode(["builds": [ReleaseNotesIndexEntry(build: "200", shortVersion: "1.0.0-nightly.200", date: "2026-12-16", highlights: 0)]])
        let noteJSON = try JSONEncoder().encode(note)
        let counter = FetchCounter()
        let fetcher = SignedFetcher(payloads: [
            "index.json": indexJSON,
            "index.json.sig": try sign(indexJSON),
            "200.json": noteJSON,
            "200.json.sig": try sign(noteJSON),
        ], counter: counter)
        let store = try #require(ReleaseNotesStore(feedURL: "http://127.0.0.1/appcast.xml", cache: cacheDir, publicKey: publicKey, fetcher: fetcher))

        let first = UpdateSpanNotes(whatsNew: whatsNew)
        await withCheckedContinuation { continuation in
            first.load(changelog, from: store) { continuation.resume() }
        }
        #expect(first.loaded)
        #expect(first.notes.count == 1)
        let fetchesAfterFirst = await counter.count
        #expect(fetchesAfterFirst > 0)

        // Second window: hydrates synchronously from in-memory cache with zero extra fetches.
        let second = UpdateSpanNotes(whatsNew: whatsNew)
        second.load(changelog, from: store) {}
        #expect(second.loaded, "a second window must hydrate synchronously instead of flashing loading dots")
        #expect(second.notes == first.notes)
        #expect(await counter.count == fetchesAfterFirst)

        // Empty span ("Maintenance and fixes") is also cached synchronously across windows.
        let emptyCacheDir = FileManager.default.temporaryDirectory.appending(path: "cmux-span-empty-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: emptyCacheDir) }
        let emptyIndexJSON = try JSONEncoder().encode(["builds": [ReleaseNotesIndexEntry]()])
        let emptyCounter = FetchCounter()
        let emptyFetcher = SignedFetcher(payloads: [
            "index.json": emptyIndexJSON,
            "index.json.sig": try sign(emptyIndexJSON),
        ], counter: emptyCounter)
        let emptyStore = try #require(ReleaseNotesStore(feedURL: "http://127.0.0.1/empty/appcast.xml", cache: emptyCacheDir, publicKey: publicKey, fetcher: emptyFetcher))

        let firstEmpty = UpdateSpanNotes(whatsNew: whatsNew)
        await withCheckedContinuation { continuation in
            firstEmpty.load(changelog, from: emptyStore) { continuation.resume() }
        }
        #expect(firstEmpty.loaded)
        #expect(firstEmpty.notes.isEmpty)
        let emptyFetches = await emptyCounter.count

        let secondEmpty = UpdateSpanNotes(whatsNew: whatsNew)
        secondEmpty.load(changelog, from: emptyStore) {}
        #expect(secondEmpty.loaded, "an empty span must hydrate synchronously to Maintenance and fixes without flashing loading dots")
        #expect(secondEmpty.notes.isEmpty)
        #expect(await emptyCounter.count == emptyFetches)

        // Missing store marks loaded synchronously rather than showing loading dots for 1.5s.
        let noStore = UpdateSpanNotes(whatsNew: whatsNew)
        noStore.load(changelog, from: nil) {}
        #expect(noStore.loaded)
        #expect(noStore.notes.isEmpty)
    }
}
