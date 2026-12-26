import CmuxNextBrowser
import Foundation
import Testing

/// New Browser Profile names "Profile N" from one past the profiles there are, skipping a name in
/// use: a count alone gave three profiles all named "Profile 3" (quick clicks while daemon creates
/// were not mirrored yet, and a name repeated after a delete).
@Suite struct BrowserProfileNextNameTests {
    private func name(_ number: Int) -> String { "Profile \(number)" }

    @Test func theCountsNameWhenItIsFree() {
        #expect(BrowserProfileNewNames.nextFreeName(taken: ["Default", "Agents"], from: 3, name: name) == "Profile 3")
    }

    @Test func aNameStillThereAfterADeleteIsSkipped() {
        // Default, Profile 2, Profile 3; Profile 2 deleted: the count says 3, which is taken.
        #expect(BrowserProfileNewNames.nextFreeName(taken: ["Default", "Profile 3"], from: 3, name: name) == "Profile 4")
    }

    private let shown = [BrowserProfileRecord(id: BrowserProfileRecord.defaultID, name: "Default"),
                         BrowserProfileRecord(id: "a", name: "Agents")]

    @Test func quickCreatesBeforeTheMirrorGetDistinctNames() {
        // The record list still shows two profiles while three creates are in flight.
        var names = BrowserProfileNewNames()
        let made = (0..<3).map { _ in names.defaults(name: nil, color: nil, existing: shown, numbered: name).name }
        #expect(made == ["Profile 3", "Profile 4", "Profile 5"])
    }

    @Test func aReservationEndsOnceItsRecordShows() {
        var names = BrowserProfileNewNames()
        #expect(names.defaults(name: nil, color: nil, existing: shown, numbered: name).name == "Profile 3")
        // Profile 3's record shows (its reservation ends); Profile 4's create is sent and never shows.
        let three = BrowserProfileRecord(id: "p3", name: "Profile 3")
        #expect(names.defaults(name: nil, color: nil, existing: shown + [three], numbered: name).name == "Profile 4")
        // Profile 3 is deleted: its name is free again; the lost create only keeps its own name.
        #expect(names.defaults(name: nil, color: nil, existing: shown, numbered: name).name == "Profile 3")
        #expect(names.defaults(name: nil, color: nil, existing: shown, numbered: name).name == "Profile 5")
    }

    @Test func aTypedNameIsKeptTrimmedAndReservesNothing() {
        var names = BrowserProfileNewNames()
        let made = names.defaults(name: "  Work ", color: "green", existing: shown, numbered: name)
        #expect(made.name == "Work")
        #expect(made.color == "green")
        #expect(names.defaults(name: nil, color: nil, existing: shown, numbered: name).name == "Profile 3")
    }

    @Test func namesCompareAsAPersonReadsThem() {
        #expect(BrowserProfileNewNames.nextFreeName(taken: [" profile 3 ", "PROFILE 4"], from: 3, name: name) == "Profile 5")
    }

    @Test func numberingNeverStartsBelowOne() {
        #expect(BrowserProfileNewNames.nextFreeName(taken: [], from: 0, name: name) == "Profile 1")
    }
}
