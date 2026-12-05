import Foundation

// S1 (DOGFOOD-CALL-2026-10-06, coordinator): the New Workspace and Import
// and Sync sidebar items are retired. Their actions stay in the palette and
// the menus. A stored layout that still holds one (the #17349 tiles, or an
// item the user added) drops it through ordinary item removals, silently:
// the last step of `layoutMigrationOps` (Rust `retired_item_ops`).
