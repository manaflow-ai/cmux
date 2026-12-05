@testable import CmuxNextApp
import CmuxNextSettings
import Foundation
import Testing

/// `debug.journal` answers every entry it has. Its page went through the encoder as one array, so a single entry the
/// encoder refuses (a non-finite number) turned the whole page into `entries: null`, and every later read that still
/// reached that entry came back empty: a fleet focus run (2026-12-01) saw no page's ready-for-keys line after its
/// first page. The boundary: `debug.journal`'s handler over a journal of its own.
struct JournalPageEncodingTests {
    private static func journal() -> InputJournal {
        let journal = InputJournal(capacity: 64)
        journal.configure(InputJournalPolicy(enabled: true, recordsCharacters: false))
        return journal
    }

    @Test func anEntryTheEncoderRefusesComesBackAsAnErrorRecordNotANullPage() throws {
        let journal = Self.journal()
        journal.append(window: "w1", .marker("before"))
        journal.appendWindowFrame(window: "w1", (x: .nan, y: 0, width: 800, height: 600))
        journal.append(window: nil, .content(tab: "tab-1", event: "ready-for-keys"))

        let page = AppControl.journal(["last": 10], in: journal)
        let entries = try #require(page["entries"]?.arrayValue, "the page is \(page.compactText)")
        try #require(entries.count == 3)
        #expect(page["stats"]?["lastSeq"] == 3)
        // The entries on either side keep their records.
        #expect(entries[0]["seq"] == 1)
        #expect(entries[0]["kind"]?["marker"] != nil)
        #expect(entries[2]["seq"] == 3)
        #expect(entries[2]["kind"]?["content"]?["event"] == "ready-for-keys")
        // The refused one says which entry and why: the encoder's error names the value it refused (its coding path
        // is the encoder's to word, so the test does not read it; a fleet host's 2026-12-01 run named no "windowFrame").
        #expect(entries[1]["seq"] == 2)
        #expect(entries[1]["window"] == "w1")
        #expect(entries[1]["kind"] == nil)
        let error = try #require(entries[1]["encodeError"]?.stringValue, "the refused entry has no error: \(entries[1].compactText)")
        #expect(error.contains("nan"), "the error does not name the refused value: \(error)")
    }

    @Test func aPageWithNothingRefusedIsEveryEntryAsBefore() throws {
        let journal = Self.journal()
        journal.append(window: "w2", .appActive(true))
        journal.append(window: "w2", .content(tab: "tab-2", event: "show"))

        let page = AppControl.journal(["last": 10], in: journal)
        #expect(page["entries"] == (try JSONValue.parse(DesyncReport.encoder.encode(journal.entries(last: 10)))))
    }
}
