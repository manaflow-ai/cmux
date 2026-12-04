import Foundation
import Testing
@testable import CmuxMobileChief

/// I37 (Aziz, 2026-12-03, on "Loading conversations…": "After 10 s turn it into the Couldn't-load
/// empty state with Retry"). Home's spinning list notes have a bound, and what shows after it is
/// the Couldn't-load empty state Home already shows for a failed read, with Retry.
@Suite struct HomeLoadingStallTests {
    @Test func theSpinningNotesStallAfterTenSeconds() {
        #expect(HomeListNote.stallAfter == .seconds(10))
        #expect(HomeListNote.connecting.spins)
        #expect(HomeListNote.loading.spins)
        #expect(!HomeListNote.updating.spins)
        #expect(!HomeListNote.none.spins)
    }

    @Test func aStalledNoteSaysItCouldNotLoadWithRetry() throws {
        let failed = try #require(HomeConnectionStatus.make(linkDown: false, macOnline: true, failed: true, retrying: false, macName: "Studio")?.empty)
        for note in [HomeListNote.connecting, .loading] {
            let stalled = try #require(note.stalled(macName: "Studio"))
            #expect(stalled == failed)
            #expect(stalled.title == "Couldn't load conversations")
            #expect(stalled.canRetry)
        }
        #expect(HomeListNote.loading.stalled(macName: nil)?.message == "Can't reach your Mac right now. It reconnects on its own.")
    }

    /// Kept rows ("Updating…") and a live list never turn into the empty state.
    @Test func notesThatDoNotSpinNeverStall() {
        #expect(HomeListNote.updating.stalled(macName: "Studio") == nil)
        #expect(HomeListNote.none.stalled(macName: "Studio") == nil)
    }

    /// The screen wires the bound: the stalled state, its Retry, and the wait that restarts.
    @Test func homeShowsTheStalledStateAfterTheWait() throws {
        let home = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxMobileChief/ConversationsHome.swift")
        let text = try String(contentsOf: home, encoding: .utf8)
        #expect(text.contains("try? await Task.sleep(for: HomeListNote.stallAfter)"))
        #expect(text.contains("case let note where listNoteStalled && note.spins:"))
        #expect(text.contains("note.stalled(macName: macTag)"))
        #expect(text.contains("primary: { retryStalledList() }"))
        #expect(text.contains("\"home.note.stalled\""))
    }
}
