use super::*;
use serde_json::json;

struct Tree {
    _dir: tempfile::TempDir,
    home: PathBuf,
    granted: PathBuf,
    other: PathBuf,
}

/// home/{granted/{a.txt, sub/b.txt, out -> ../other}, other/secret.txt}
fn tree() -> Tree {
    let dir = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(dir.path().join("home")).unwrap();
    let home = dir.path().join("home").canonicalize().unwrap();
    let granted = home.join("granted");
    let other = home.join("other");
    std::fs::create_dir_all(granted.join("sub")).unwrap();
    std::fs::create_dir_all(&other).unwrap();
    std::fs::write(granted.join("a.txt"), "a").unwrap();
    std::fs::write(granted.join("sub/b.txt"), "b").unwrap();
    std::fs::write(other.join("secret.txt"), "s").unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink(&other, granted.join("out")).unwrap();
    Tree { _dir: dir, home, granted, other }
}

fn grants(t: &Tree, expires_at: Option<u64>) -> Vec<ReadGrant> {
    vec![grant("vm-1", &t.granted, &t.home, expires_at, "g1".into()).unwrap()]
}

fn read(path: &Path) -> Value {
    json!({"path": path.to_string_lossy()})
}

#[test]
fn a_granted_folder_reads_and_lists() {
    let t = tree();
    let g = grants(&t, None);
    let out = admit(&g, "vm-1", 0, "fs.read", &read(&t.granted.join("sub/b.txt"))).unwrap();
    assert_eq!(out["path"], t.granted.join("sub/b.txt").to_string_lossy().as_ref());
    assert!(admit(&g, "vm-1", 0, "fs.list", &read(&t.granted)).is_ok());
    let glob = json!({"root": t.granted.to_string_lossy(), "pattern": "**/*.txt"});
    assert!(admit(&g, "vm-1", 0, "fs.glob", &glob).is_ok());
}

#[test]
fn only_reads_are_covered() {
    let t = tree();
    let g = grants(&t, None);
    for action in ["fs.write", "fs.edit", "fs.patch", "exec", "nope"] {
        let (code, _) = admit(&g, "vm-1", 0, action, &read(&t.granted.join("a.txt"))).unwrap_err();
        assert_eq!(code, NOT_GRANTED, "{action}");
    }
}

#[test]
fn another_machine_or_folder_is_refused() {
    let t = tree();
    let g = grants(&t, None);
    assert!(admit(&g, "vm-2", 0, "fs.read", &read(&t.granted.join("a.txt"))).is_err());
    assert!(admit(&g, "vm-1", 0, "fs.read", &read(&t.other.join("secret.txt"))).is_err());
    assert!(admit(&[], "vm-1", 0, "fs.read", &read(&t.granted.join("a.txt"))).is_err());
}

#[test]
fn dot_dot_and_symlinks_cannot_leave_the_folder() {
    let t = tree();
    let g = grants(&t, None);
    let dotdot = t.granted.join("sub/../../other/secret.txt");
    assert!(admit(&g, "vm-1", 0, "fs.read", &read(&dotdot)).is_err());
    #[cfg(unix)]
    assert!(admit(&g, "vm-1", 0, "fs.read", &read(&t.granted.join("out/secret.txt"))).is_err());
    for pattern in ["../other/*", "/etc/*", "sub/../../*", "~/x"] {
        let glob = json!({"root": t.granted.to_string_lossy(), "pattern": pattern});
        assert!(admit(&g, "vm-1", 0, "fs.glob", &glob).is_err(), "{pattern}");
    }
    let grep = json!({"root": t.granted.to_string_lossy(), "pattern": "x", "glob": "../*"});
    assert!(admit(&g, "vm-1", 0, "fs.grep", &grep).is_err());
}

#[test]
fn a_relative_path_is_refused() {
    let t = tree();
    let g = grants(&t, None);
    assert!(admit(&g, "vm-1", 0, "fs.read", &json!({"path": "a.txt"})).is_err());
    assert!(admit(&g, "vm-1", 0, "fs.read", &json!({})).is_err());
}

#[test]
fn an_expired_or_revoked_grant_stops_the_next_call() {
    let t = tree();
    let path = read(&t.granted.join("a.txt"));
    let g = grants(&t, Some(100));
    assert!(admit(&g, "vm-1", 99, "fs.read", &path).is_ok());
    assert!(admit(&g, "vm-1", 100, "fs.read", &path).is_err());
    assert!(any_live(&g, "vm-1", 99));
    assert!(!any_live(&g, "vm-1", 100));
    let mut g = grants(&t, None);
    assert!(revoke(&mut g, "g1"));
    assert!(!revoke(&mut g, "g1"));
    assert!(admit(&g, "vm-1", 0, "fs.read", &path).is_err());
}

#[test]
fn home_root_and_missing_folders_cannot_be_granted() {
    let t = tree();
    assert!(grant("vm-1", &t.home, &t.home, None, "x".into()).is_err());
    assert!(grant("vm-1", t.home.parent().unwrap(), &t.home, None, "x".into()).is_err());
    assert!(grant("vm-1", Path::new("/"), &t.home, None, "x".into()).is_err());
    assert!(grant("vm-1", &t.granted.join("a.txt"), &t.home, None, "x".into()).is_err());
    assert!(grant("vm-1", &t.granted.join("missing"), &t.home, None, "x".into()).is_err());
    assert!(grant("", &t.granted, &t.home, None, "x".into()).is_err());
}

#[test]
fn the_file_round_trips_and_a_bad_file_grants_nothing() {
    let t = tree();
    let file = t.home.join("read-grants.json");
    assert!(load(&file).is_empty());
    let g = grants(&t, Some(5));
    save_store(&file, &Store { grants: g.clone(), ..Store::default() }).unwrap();
    assert_eq!(load(&file), g);
    std::fs::write(&file, "{not json").unwrap();
    assert!(load(&file).is_empty());
}
