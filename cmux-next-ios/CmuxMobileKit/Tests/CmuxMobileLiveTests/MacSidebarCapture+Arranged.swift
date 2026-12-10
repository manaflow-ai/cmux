// Test fixture: a Mac daemon's replies, captured read-only on 2026-12-02 with ids renamed (MacSidebarOrderTests).

extension MacSidebarCapture {
    /// A Nightly daemon arranged with the Mac sidebar's own document verbs after old-verb setup: a group dragged to the top, a workspace under it, one dropped above another group, an unpin of a legacy-flagged pin and a pin made after the switch.
    static let arrangedOnTheMac = MacSidebarCapture(
        registryID: "s0",
        /// `list-workspaces`, daemon order: key, resource id, legacy pinned flag (1).
        workspaces: """
k0 ws_r0 0
k1 ws_r1 1
k2 ws_r2 0
k3 ws_r3 0
k4 ws_r4 0
k5 ws_r5 0
k6 ws_r6 0
k7 ws_r7 0
""",
        /// `list-personal` rows: session, key, index, group (`-` none).
        personalRows: """
s0 k5 0 g0
s0 k7 1 -
s0 k6 2 -
s0 k4 3 -
s0 k3 4 g1
s0 k2 5 g1
s0 k1 6 -
s0 k0 7 -
""",
        /// `list-personal` groups: id, index, top_index, collapsed, color.
        personalGroups: """
g0 0 0 0 -
g1 1 0 0 -
""",
        /// `sidebar.get` workspace (w) and group (g) items: id, section, order, parent (`-`), then the ref (session, resource id) or collapsed and color.
        documentItems: """
w itm_w_s0_ws_r4 sec_pinned V - s0 ws_r4
w itm_w_s0_ws_r1 sec_m_s0 L - s0 ws_r1
g itm_g_g0 sec_m_s0 M - 0 -
w itm_w_s0_ws_r5 sec_m_s0 V itm_g_g0 s0 ws_r5
w itm_w_s0_ws_r7 sec_m_s0 MV - s0 ws_r7
w itm_w_s0_ws_r6 sec_m_s0 MW - s0 ws_r6
g itm_g_g1 sec_m_s0 N - 0 -
w itm_w_s0_ws_r3 sec_m_s0 U itm_g_g1 s0 ws_r3
w itm_w_s0_ws_r2 sec_m_s0 V itm_g_g1 s0 ws_r2
w itm_w_s0_ws_r0 sec_m_s0 V - s0 ws_r0
""",
        /// `sidebar_layout.get` Pinned tiles: item id, ref value.
        layoutPins: """
itm_w_s0_ws_r4 s0:ws_r4
"""
    )
}
