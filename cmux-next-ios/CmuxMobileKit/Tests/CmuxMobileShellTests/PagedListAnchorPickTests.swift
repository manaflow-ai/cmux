#if os(iOS)
@testable import CmuxMobileDesign
import Testing

/// The order ``PagedListController``'s restore tries the anchored rows in (plain data).
@Suite struct PagedListAnchorPickTests {
    @Test func theRestoreTriesTheRowBeingReadFirstThenTheRowsAfterItThenThoseBefore() {
        #expect(PagedListAnchorPick.candidates(count: 4, reading: 1, straddles: true) == [1, 2, 3, 0])
        #expect(PagedListAnchorPick.candidates(count: 4, reading: 0, straddles: true) == [0, 1, 2, 3])
        #expect(PagedListAnchorPick.candidates(count: 4, reading: 2, straddles: false) == [2, 3, 1, 0])
        // Without a row being read: every row, less a cut first row.
        #expect(PagedListAnchorPick.candidates(count: 4, reading: nil, straddles: true) == [1, 2, 3])
        #expect(PagedListAnchorPick.candidates(count: 4, reading: nil, straddles: false) == [0, 1, 2, 3])
        #expect(PagedListAnchorPick.candidates(count: 1, reading: nil, straddles: true) == [0])
        #expect(PagedListAnchorPick.candidates(count: 4, reading: 7, straddles: false) == [0, 1, 2, 3])
        #expect(PagedListAnchorPick.candidates(count: 0, reading: nil, straddles: false).isEmpty)
    }
}
#endif
