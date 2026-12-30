use super::*;

#[test]
fn dir_store_round_trips() {
    let dir = std::env::temp_dir().join(format!("cmux-bundle-store-{}", std::process::id()));
    let mut s = DirStore::new(&dir);
    let id = [0xab; 32];
    assert!(!s.has(&id));
    assert_eq!(s.get(&id).unwrap(), None);
    s.put(&id, b"sealed").unwrap();
    s.put(&id, b"ignored").unwrap();
    assert_eq!(s.get(&id).unwrap().as_deref(), Some(&b"sealed"[..]));
    std::fs::remove_dir_all(&dir).ok();
}

#[test]
fn get_into_reuses_buffer_and_clears_on_miss() {
    let dir =
        std::env::temp_dir().join(format!("cmux-bundle-store-getinto-{}", std::process::id()));
    let mut ds = DirStore::new(&dir);
    let mut ms = MemStore::default();
    let id1 = [0x11; 32];
    let id2 = [0x22; 32];
    let missing = [0x33; 32];
    ds.put(&id1, b"alpha").unwrap();
    ds.put(&id2, b"bravo-longer").unwrap();
    ms.put(&id1, b"alpha").unwrap();
    ms.put(&id2, b"bravo-longer").unwrap();

    let mut buf = Vec::new();
    for store in [&ds as &dyn Store, &ms as &dyn Store] {
        assert!(store.get_into(&id1, &mut buf).unwrap());
        assert_eq!(buf, b"alpha");
        assert!(store.get_into(&id2, &mut buf).unwrap());
        assert_eq!(buf, b"bravo-longer");
        assert!(!store.get_into(&missing, &mut buf).unwrap());
        assert!(buf.is_empty());
    }
    std::fs::remove_dir_all(&dir).ok();
}
