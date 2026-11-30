use super::*;

#[test]
fn a_saved_coord_passes_the_egress_gate_and_nothing_else_does() {
    cmux_egress::set_mode(cmux_egress::Mode::Enforce);
    let dir = std::env::temp_dir().join(format!("weft-state-file-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("state.json");
    let saved = StateFile {
        coord: "https://weft-state-named-test.org".into(),
        tailnet: "t".into(),
        node_id: "n".into(),
        name: "device".into(),
        address: Ipv6Addr::LOCALHOST,
        machine_seed: String::new(),
        node_private: String::new(),
    };
    // Saved with the egress gate untouched: only the load names the host.
    std::fs::write(&path, serde_json::to_vec(&saved).unwrap()).unwrap();
    let loaded = StateFile::load(&path).unwrap().unwrap();
    let _ = std::fs::remove_dir_all(&dir);
    assert_eq!(loaded.coord, "https://weft-state-named-test.org");
    assert!(cmux_egress::check("weft-state-named-test.org", "test").is_ok());
    assert!(cmux_egress::check("unrelated-weft-state-test.org", "test").is_err());
}
