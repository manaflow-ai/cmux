use super::*;

#[test]
fn ffi_store_round_trips_through_its_file() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("last-place.json").to_string_lossy().into_owned();
    let store = LastPlaceStore::open(path.clone());
    assert_eq!(store.restore(vec!["w1".into()], None), None);
    let at = store.note_location(Some("w1".into()), Some(LastPlaceScreen::Chat), Some("c1".into()), 1_000);
    assert_eq!(at, Some(1_000 + QUIET_MS));
    let anchor = LastPlaceAnchor { row: "m4".into(), offset: 18.0 };
    store.note_scroll("w1".into(), "c1".into(), Some(anchor.clone()), 1_100);
    assert!(store.flush());

    let store = LastPlaceStore::open(path);
    assert_eq!(store.scroll_for("w1".into(), "c1".into()), Some(anchor.clone()));
    assert_eq!(
        store.restore(vec!["w0".into(), "w1".into()], Some(vec!["c1".into()])),
        Some(LastPlaceRecord {
            workspace_id: "w1".into(),
            screen: Some(LastPlaceScreen::Chat),
            item_id: Some("c1".into()),
            anchor: Some(anchor),
            selection: Some("c1".into()),
        })
    );
    // The workspace closed since: the list.
    assert_eq!(store.restore(vec!["w2".into()], None), None);
}
