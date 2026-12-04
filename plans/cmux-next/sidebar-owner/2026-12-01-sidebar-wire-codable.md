- 2026-12-01 (#69602, lane/swift-out-wts-h-sidebar-layout): `5de51cd9344` builds the sidebar layout wire's Codable
  from the Rust serde types (generated), in place of the hand-written SidebarLayoutWire structs. A logic port: the
  rows, heights and positions are the Rust fold rule's, the same pixels as before; its trailer said "none (logic port,
  same pixels)" instead of the form the gate reads, so it is logged here.
  Sidebar-Look: no visual change
