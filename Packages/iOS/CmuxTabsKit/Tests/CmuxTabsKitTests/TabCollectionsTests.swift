@testable import CmuxTabsKit
import Foundation
import Testing

struct TabCollectionsTests {
    @Test func pinnedItemsComeFirstInPinOrder() {
        var p = TabPins()
        p.pin("c"); p.pin("a")
        #expect(p.arranged(["a", "b", "c", "d"]) == ["c", "a", "b", "d"])
        #expect(p.count(in: ["a", "b", "c", "d"]) == 2)
        p.unpin("c")
        #expect(p.arranged(["a", "b", "c", "d"]) == ["a", "b", "c", "d"])
    }

    @Test func pinsOfClosedTabsAreIgnoredAndDropped() {
        var p = TabPins(keys: ["gone", "b"])
        #expect(p.arranged(["a", "b"]) == ["b", "a"])
        #expect(p.count(in: ["a", "b"]) == 1)
        p.retain(["a", "b"])
        #expect(p.keys == ["b"])
    }

    @Test func pinsPersistPerHost() {
        let d = UserDefaults(testSuiteName: "TabCollectionsTests")!
        d.removePersistentDomain(forName: "TabCollectionsTests")
        TabPins(keys: ["x"]).save(host: "h1", to: d)
        #expect(TabPins.load(host: "h1", from: d).keys == ["x"])
        #expect(TabPins.load(host: "h2", from: d).keys.isEmpty)
    }

    @Test func selectionTogglesAndBulkActionsFollowGridOrder() {
        var s = TabSelection()
        s.toggle("c"); s.toggle("a"); s.toggle("b"); s.toggle("b")
        #expect(s.count == 2 && s.contains("a") && !s.contains("b"))
        #expect(s.keys(in: ["a", "b", "c"]) == ["a", "c"])
        #expect(s.title == "2 Selected" && s.closeTitle == "Close 2 Tabs")
        #expect(s.stateTitle("a") == "Selected" && s.stateTitle("b") == "Not Selected")
        #expect(s.pinTitle == "Pin 2 Tabs" && s.copyTitle == "Copy 2 Links")
        s.retain(["c"])
        #expect(s.keys(in: ["a", "c"]) == ["c"] && s.closeTitle == "Close 1 Tab")
        #expect(s.title == "1 Selected")
        s.toggle("c")
        // With none selected the bar says what the mode is, not "0 Selected".
        #expect(s.isEmpty && s.title == "Select Tabs")
    }

    /// Select Tabs' More is in the bar only for a source that can fill it, and takes a tap only
    /// when it has a row for this selection.
    @Test func selectMoreIsOfferedOnlyWithRowsToShow() {
        var s = TabSelection()
        // Nothing selected: no row, whatever the source offers.
        #expect(s.more(pins: true, links: 0, anyLinks: true) == .init(pinTitle: nil, copyTitle: nil, isOffered: true))
        #expect(!s.more(pins: true, links: 0, anyLinks: true).isEnabled)
        s.toggle("a"); s.toggle("b")
        // A source that neither pins nor has links: no button at all.
        let none = s.more(pins: false, links: 0, anyLinks: false)
        #expect(!none.isOffered && !none.isEnabled)
        // Links somewhere, none in this selection: the button stays, disabled.
        let elsewhere = s.more(pins: false, links: 0, anyLinks: true)
        #expect(elsewhere.isOffered && !elsewhere.isEnabled)
        #expect(s.more(pins: false, links: 2, anyLinks: true).copyTitle == "Copy 2 Links")
        let both = s.more(pins: true, links: 1, anyLinks: true)
        #expect(both.pinTitle == "Pin 2 Tabs" && both.copyTitle == "Copy 2 Links" && both.isEnabled)
    }
}
