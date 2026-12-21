# Workspaces list drawn by the shared Metal list renderer (CmuxMetalList), behind a switch

- Section: Sidebar
- Mac sends: nothing new; the Mac sidebar's Metal renderer (`Packages/Shared/CmuxMetalList`) draws the phone's Workspaces list from the same rows
- Phone: Workspaces list with `CMUX_METAL_LIST=1` at launch or Settings > Developer > Switches > Workspaces Metal List (`devswitch.workspaces.metal`); off draws today's UICollectionView list
- State: partial
- Notes: prototype behind a developer switch (branch msb-ios-metal). Same model, menus, swipe actions, drag to reorder (the same gap rules and `row_drop` planning as #87103), VoiceOver actions; rename is inline. Not the default: the UICollectionView list stays the shipped one
