use super::*;

#[test]
fn terminal_placement_accepts_public_tabs_and_legacy_surfaces_only() {
    let ws = "ABCDEFAB-CDEF-ABCD-EFAB-CDEFABCDEFAB";
    let tab = "tab_0123456789abcdef0123456789abcdef";
    for (key, id) in [
        ("CMUX_TAB_ID", tab),
        ("CMUX_SURFACE_ID", ws),
        ("CMUX_TUI_TERMINAL_ID", "term_0123456789abcdef0123456789abcdef"),
    ] {
        let params = json!({"env": {"CMUX_WORKSPACE_ID":ws, (key):id}});
        let env = parse(Some(&params)).unwrap();
        let placement = terminal_placement(|k| env.get(k).cloned());
        assert_eq!(placement, Some((ws.into(), key.into(), id.into())));
        for bad in [
            "",
            "cmux://tab/tab_0123456789abcdef0123456789abcdef",
            "/tmp/sock",
            " tab",
            "ws_0123456789abcdef0123456789abcdef",
        ] {
            assert!(parse(Some(&json!({"env": {(key):bad}}))).is_err());
        }
    }
    assert!(terminal_placement(|_| Some("garbage".into())).is_none());
    assert!(parse(Some(&json!({"env": {"CMUX_TUI_SOCKET":tab}}))).is_err());
}
