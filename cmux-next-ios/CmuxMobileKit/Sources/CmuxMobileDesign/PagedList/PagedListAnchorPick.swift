#if os(iOS)
import CmuxMobileListKit

/// The order in which ``PagedListController``'s restore tries the anchored rows after an update:
/// the shared anchor ledger's rules (``ListAnchorLedger/candidates(count:reading:straddles:)`` and
/// ``ListAnchorLedger/keptItsPlace(oldGap:newGap:)``). Kept as a name until PagedList's view layer goes.
typealias PagedListAnchorPick = ListAnchorLedger
#endif
