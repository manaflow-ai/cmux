use super::*;

#[test]
fn key_messages_round_trip() {
    let secret = [7u8; 32];
    assert_eq!(parse_key_message(&key_message(&secret)), Some(secret));
    assert_eq!(parse_key_message(b"{\"v\":2,\"key\":\"00\"}"), None);
    assert_eq!(parse_key_message(b"{\"path\":\"/x\"}"), None);
}

#[test]
fn eviction_drops_the_oldest_until_under_the_cap() {
    let dir = tempfile_dir();
    let mut store = cmux_bundle::store::DirStore::new(&dir);
    use cmux_bundle::store::Store;
    let ids: Vec<[u8; 32]> = (0..4u8).map(|i| [i; 32]).collect();
    for (i, id) in ids.iter().enumerate() {
        store.put(id, &[0u8; 1000]).unwrap();
        let name = cmux_bundle::hex(id);
        let file = std::fs::File::options().write(true).open(dir.join(&name[..2]).join(&name)).unwrap();
        file.set_modified(std::time::SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(i as u64 * 10))
            .unwrap();
    }
    evict(&dir, 2500);
    assert!(!store.has(&ids[0]) && !store.has(&ids[1]));
    assert!(store.has(&ids[2]) && store.has(&ids[3]));
    std::fs::remove_dir_all(&dir).ok();
}

fn tempfile_dir() -> std::path::PathBuf {
    let dir = std::env::temp_dir().join(format!("cmux-bundle-evict-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}
