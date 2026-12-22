# Workspaces list drawn by the shared Metal list renderer (CmuxMetalList), behind a switch

- Section: Sidebar
- Mac sends: nothing new; the Mac sidebar's Metal renderer (`Packages/Shared/CmuxMetalList`) draws the phone's Workspaces list from the same rows
- Phone: Workspaces list with `CMUX_METAL_LIST=1` at launch or Settings > Developer > Switches > Workspaces Metal List (`devswitch.workspaces.metal`); off draws today's UICollectionView list
- State: partial
- Notes: prototype behind a developer switch (branch msb-ios-metal). Same model, menus, swipe actions, drag to reorder (the same gap rules and `row_drop` planning as #87103, its settle tests run on both lists), VoiceOver actions; rename is inline. Not the default: the UICollectionView list stays the shipped one. Partial because: at 5000 rows a data change (stream, pin, fold, insert) re-diffs the whole list and drops frames where the UICollectionView list does not; the pull-down search field does not show on the Metal list; the working mark is a static arc; at accessibility sizes names break at other words. Scrolling is faster than the UICollectionView list (5000-row fling: 2-3 hitches against 49-109)
