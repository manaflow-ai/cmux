use super::*;

#[test]
fn round_trips_and_refuses_a_newer_ledger() {
    let dir = tempfile::tempdir().unwrap();
    let mut ledger = load(dir.path()).unwrap();
    assert_eq!(ledger.version, VERSION);
    ledger.sources.entry("src".into()).or_default().workspaces.insert("k1".into(), "ws_1".into());
    save(dir.path(), &ledger).unwrap();
    let loaded = load(dir.path()).unwrap();
    assert_eq!(loaded.done_workspaces("src"), ["k1"]);
    std::fs::write(path(dir.path()), r#"{"version": 99}"#).unwrap();
    assert!(load(dir.path()).is_err());
}
