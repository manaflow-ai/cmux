#if os(iOS) && DEBUG
@testable import CmuxMobileDesign
import CoreGraphics
import Testing

/// A view above the row being read that changes height while the person pulls the list past its top
/// edge is taken up by the offset (stress runs 47393789191 and 47393777151 at e059088b; the full set
/// passed with it in stress run 47671220495 at 909b340).
@Suite struct PagedListPastTopTests {
    /// up-fast-edits: trail `d-22.7,@a37+0.0,m-22.0,m_+22.0,m_+22.0,m_+22.0,r-22.0,c-22.0` at offset
    /// -44.7 with no top inset; the three rows above the row read grew 22 pt each and moved it 66 pt.
    @Test func upFastEditsRowsAboveTheReadRowAreTakenUp() {
        #expect(PagedListPastTop.absorbs(offset: -44.666666666666970, insetTop: 0, aboveReading: true))
        #expect(!PagedListPastTop.absorbs(offset: -44.666666666666970, insetTop: 0, aboveReading: false))
    }

    /// down-medium-sections: trail `d-56.7,m_+64.3,L+64.0` at offset -56.7 (before the layout move);
    /// the view above the row read grew 64.3 pt.
    @Test func downMediumSectionsViewAboveTheReadRowIsTakenUp() {
        #expect(PagedListPastTop.absorbs(offset: -56.666666666686070, insetTop: 0, aboveReading: true))
    }

    /// At rest at the top edge, or within half a point of it, nothing changes: the reader's top edge
    /// rule decides.
    @Test func atTheTopEdgeNothingIsTakenUp() {
        #expect(!PagedListPastTop.absorbs(offset: 0, insetTop: 0, aboveReading: true))
        #expect(!PagedListPastTop.absorbs(offset: -100.3, insetTop: 100, aboveReading: true))
        #expect(!PagedListPastTop.absorbs(offset: 120, insetTop: 0, aboveReading: true))
    }
}
#endif
