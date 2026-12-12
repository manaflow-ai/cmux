import CmuxMobileListKit
import Testing

/// Which slice of rows stays in memory (the window math PagedListModel used inline before).
@Suite struct ListWindowTests {
    @Test func aBoundedWindowKeepsAtLeastTheMinimum() {
        #expect(ListWindow.bounded(10).rows == ListWindow.minimumRows)
        #expect(ListWindow.bounded(500).rows == 500)
        #expect(ListWindow(rows: 0).rows == 1)
    }

    @Test func theReaderStaysInTheMiddleHalf() {
        let window = ListWindow(rows: 200)
        // In the middle half: nothing moves.
        #expect(!window.needsRecenter(reader: 50, atNewest: false, atOldest: false))
        #expect(!window.needsRecenter(reader: 150, atNewest: false, atOldest: false))
        // In an outer quarter with more rows past it: recenter.
        #expect(window.needsRecenter(reader: 49, atNewest: false, atOldest: false))
        #expect(window.needsRecenter(reader: 151, atNewest: false, atOldest: false))
        // An outer quarter at the list's own end stays.
        #expect(!window.needsRecenter(reader: 10, atNewest: true, atOldest: false))
        #expect(!window.needsRecenter(reader: 190, atNewest: false, atOldest: true))
        // A reader out of the window always recenters it, half a window after its start.
        #expect(window.needsRecenter(reader: nil, atNewest: true, atOldest: true))
        #expect(window.recenterLead == 100)
    }

    @Test func aMoveNeverPassesTheReader() {
        let window = ListWindow(rows: 200)
        // Toward older rows the reader ends a quarter window from the newer side.
        #expect(window.shift(.older, reader: 180) == 50)
        #expect(window.shift(.older, reader: 50) == nil)
        // Toward newer rows, three quarters.
        #expect(window.shift(.newer, reader: 20) == 150)
        #expect(window.shift(.newer, reader: 150) == nil)
    }

    @Test func theShownRunIsTheLoadedRowsAroundTheReader() {
        let loaded: Set<Int> = [0, 1, 2, 4, 5, 6, 7, 9]
        #expect(ListWindow.shownRun(count: 10, center: 5) { loaded.contains($0) } == 4...7)
        #expect(ListWindow.shownRun(count: 10, center: 1) { loaded.contains($0) } == 0...2)
        // The reader's row is still loading: the first loaded run shows.
        #expect(ListWindow.shownRun(count: 10, center: 3) { loaded.contains($0) } == 0...2)
        // Past the end: the last row is the center.
        #expect(ListWindow.shownRun(count: 10, center: 40) { loaded.contains($0) } == 9...9)
        #expect(ListWindow.shownRun(count: 10, center: 0) { _ in false } == nil)
        #expect(ListWindow.shownRun(count: 0, center: 0) { _ in true } == nil)
    }
}
