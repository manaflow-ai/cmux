# Workspaces list drawn by the shared Metal list renderer (CmuxMetalList), behind a switch

- Section: Sidebar
- Mac sends: nothing new; the Mac sidebar's Metal renderer (`Packages/Shared/CmuxMetalList`) draws the phone's Workspaces list from the same rows
- Phone: Workspaces list with `CMUX_METAL_LIST=1` at launch or Settings > Developer > Switches > Workspaces Metal List (`devswitch.workspaces.metal`); off draws today's UICollectionView list
- State: partial
- Notes: prototype behind a developer switch (branch msb-ios-metal). Same model, menus, swipe actions, drag to reorder (the same gap rules and `row_drop` planning as #87103, its settle tests run on both lists), VoiceOver actions, the pull-down search field, inline rename; the working row's spinner and shimmer are the row's own animated views. Not the default: the UICollectionView list stays the shipped one. Measured on a 60 Hz simulator, 3 passes: no blank frames; a 5000-row fling has no hitches against 43-63; stream, fold, pin and insert cost less main-thread time than the UICollectionView list in most rows. Partial because: opening a 5000-row list takes longer (about 390-425 ms against 340-350) as the Metal list lays out every row, not one page; one fold measure at 500 rows costs more main-thread time; at accessibility sizes names break at other words; 120 Hz, a finger drag and VoiceOver are not yet checked by hand.
