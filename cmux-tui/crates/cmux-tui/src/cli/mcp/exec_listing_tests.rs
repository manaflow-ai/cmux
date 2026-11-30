use super::*;

fn names(pairs: &[(&str, &str)]) -> Vec<(String, String, Option<String>)> {
    pairs.iter().map(|(a, b)| ((*a).to_owned(), (*b).to_owned(), Some("k".to_owned()))).collect()
}

/// A stored answer reads back whole under its key; another chat's servers, client or mode is
/// another key.
#[test]
fn an_answer_reads_back_under_its_own_key() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("mcp-upstreams");
    let chat = names(&[("cmux-secrets", "secrets")]);
    let key = key(&chat, false, false);
    assert!(load(&dir, &key).is_none());
    let tools = vec![json!({"name": "cmux_exec", "description": "Run"})];
    store(&dir, &key, &tools);
    assert_eq!(load(&dir, &key), Some(tools));
    assert_ne!(key, self::key(&names(&[]), false, false));
    assert_ne!(key, self::key(&chat, true, false));
    assert_ne!(key, self::key(&chat, false, true));
    // Another build of the same server lists other tools: another key.
    let rebuilt = vec![("cmux-secrets".to_owned(), "secrets".to_owned(), Some("k2".to_owned()))];
    assert_ne!(key, self::key(&rebuilt, false, false));
    assert!(key.starts_with("exec-"));
}

/// A torn, empty or foreign entry reads as none, so the answer is worked out as before.
#[cfg(unix)]
#[test]
fn a_torn_or_open_entry_reads_as_none() {
    use std::os::unix::fs::PermissionsExt as _;
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join("mcp-upstreams");
    let key = key(&[], false, false);
    store(&dir, &key, &[json!({"name": "cmux_exec"})]);
    let file = dir.join(&key);
    assert_eq!(std::fs::metadata(&file).unwrap().permissions().mode() & 0o777, 0o600);
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o644)).unwrap();
    assert!(load(&dir, &key).is_none());
    std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
    std::fs::write(&file, "{\"tools\": [").unwrap();
    assert!(load(&dir, &key).is_none());
    std::fs::write(&file, "{\"tools\": []}").unwrap();
    assert!(load(&dir, &key).is_none());
    std::fs::write(&file, "{\"tools\": [{\"description\": \"no name\"}]}").unwrap();
    assert!(load(&dir, &key).is_none());
}
