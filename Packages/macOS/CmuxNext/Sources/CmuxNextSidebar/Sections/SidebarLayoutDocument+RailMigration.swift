import Foundation

// The window rail (Leo, 2026-10-03) moved the destinations out of the
// sidebar's sections and changed the default layout; R52 (Lawrence,
// 2026-10-03) removed the rail. A stored layout that still equals an older
// default moves to the current one; a layout the user changed in any way is
// theirs and never migrates. The migrations (rail and footer defaults, then
// built-in Home and App Store to app items (R63/R64), then retired items)
// are the Rust planner's (`cmux_layout_reducer::sidebar_layout_plan`,
// `layout_migration_ops`): new logic goes in Rust, not in the UI layer.
extension SidebarLayoutDocument {
    /// Home's item: the cmux/home app (R63/R64).
    public nonisolated static let homeRef = LayoutItemRef.app("cmux/home")

    /// Built-ins that are first-party apps now (R63/R64).
    public nonisolated static let firstPartyApps: [SidebarBuiltIn: String] = [.home: "cmux/home", .appStore: "cmux/app-store"]

    /// Every migration in order, as one op list that applies to this layout;
    /// none when nothing migrates. They are ordinary layout ops, so the owner
    /// applies and syncs them like any edit, and items keep their ids.
    public nonisolated var layoutMigrationOps: [SidebarLayoutOp] {
        SidebarLayoutReducer.plan(.migrate(self)).ops ?? []
    }

    /// `layoutMigrationOps`. Recents adds nothing since All chats left the
    /// sidebar (cx-n0i9, `recentsMigrationOps`), so the flag changes no op.
    public nonisolated func layoutMigrationOps(offeringRecents: Bool) -> [SidebarLayoutOp] { layoutMigrationOps }

    /// Removals of the items that name a home workspace (`homeRefs`): the Chief item stands for those, and with the
    /// Chief off the sidebar one listed as a "home" row that a pin or a move stored here (Leo 2026-12-10). The Rust
    /// planner's `stray_home_item_ops`; `SidebarStrayHome` runs it once per Mac.
    public nonisolated func strayHomeItemOps(homeRefs: [LayoutItemRef]) -> [SidebarLayoutOp] {
        homeRefs.isEmpty ? [] : SidebarLayoutReducer.plan(.strayHomeItems(self, homeRefs: homeRefs)).ops ?? []
    }
}
