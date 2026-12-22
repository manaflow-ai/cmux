//! What a helper app saves: kept across a daemon restart, apart per tab and
//! per helper, all or nothing, inside its limits, and gone only on purpose.

use std::collections::BTreeSet;

use serde_json::json;

use super::*;

const ONE: &str = "h00000000000000000000000000000001";
const TWO: &str = "h00000000000000000000000000000002";
const TAB_A: &str = "tab_0000000000000000000000000000000a";
const TAB_B: &str = "tab_0000000000000000000000000000000b";

/// A session's state folder, removed when the test ends.
struct Root(PathBuf);

impl Root {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let name = format!(
            "cmux-helper-storage-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        );
        let root = std::env::temp_dir().join(name);
        std::fs::create_dir_all(&root).unwrap();
        Self(root)
    }

    /// The storage as a daemon that starts now finds it.
    fn daemon(&self) -> HelperStorage {
        HelperStorage::new(Some(self.0.clone()))
    }
}

impl Drop for Root {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn map(value: Value) -> Map<String, Value> {
    value.as_object().unwrap().clone()
}

/// What the scope holds, opened at time 0.
fn values(storage: &HelperStorage, helper: &str, tab: Option<&str>) -> Value {
    Value::Object(storage.open(helper, tab, 0).unwrap().values)
}

fn save(storage: &HelperStorage, helper: &str, tab: Option<&str>, changes: Value) {
    storage.open(helper, tab, 0).unwrap();
    storage.write(helper, tab, &map(changes)).unwrap();
}

#[test]
fn each_tab_and_each_helper_keeps_its_own_values_across_a_restart() {
    let root = Root::new();
    let storage = root.daemon();
    save(&storage, ONE, Some(TAB_A), json!({"count": 3, "note": "a"}));
    save(&storage, ONE, Some(TAB_B), json!({"count": 5}));
    save(&storage, ONE, None, json!({"theme": "dark"}));
    save(&storage, TWO, Some(TAB_A), json!({"count": 100}));
    save(&storage, ONE, Some(TAB_A), json!({"note": null, "count": 4}));
    let folder = storage.open(ONE, Some(TAB_A), 0).unwrap().directory.unwrap();
    std::fs::write(folder.join("big"), "data").unwrap();
    drop(storage);

    let storage = root.daemon();
    assert_eq!(values(&storage, ONE, Some(TAB_A)), json!({"count": 4}));
    assert_eq!(values(&storage, ONE, Some(TAB_B)), json!({"count": 5}));
    assert_eq!(values(&storage, ONE, None), json!({"theme": "dark"}));
    assert_eq!(values(&storage, TWO, Some(TAB_A)), json!({"count": 100}));
    assert_eq!(values(&storage, TWO, None), json!({}));
    let folders: BTreeSet<PathBuf> =
        [(ONE, Some(TAB_A)), (ONE, Some(TAB_B)), (ONE, None), (TWO, Some(TAB_A)), (TWO, None)]
            .into_iter()
            .map(|(helper, tab)| storage.open(helper, tab, 0).unwrap().directory.unwrap())
            .collect();
    assert_eq!(folders.len(), 5, "each scope has its own folder");
    assert_eq!(std::fs::read_to_string(folder.join("big")).unwrap(), "data");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&folder).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o700, "the folder is the person's only");
    }
}

#[test]
fn a_refused_write_changes_nothing() {
    let root = Root::new();
    let storage = root.daemon();
    save(&storage, ONE, Some(TAB_A), json!({"kept": 1}));
    let refused = |changes: Value| {
        let refusal = storage.write(ONE, Some(TAB_A), &map(changes)).unwrap_err();
        assert_eq!(values(&storage, ONE, Some(TAB_A)), json!({"kept": 1}));
        refusal.reason
    };
    assert_eq!(refused(json!({"kept": 2, "": 1})), "key_invalid");
    assert_eq!(refused(json!({"kept": 2, ("k".repeat(MAX_KEY_BYTES + 1)): 1})), "key_invalid");
    let large = "x".repeat(MAX_VALUE_BYTES);
    assert_eq!(refused(json!({"kept": 2, "large": large})), "value_too_large");
    let fits = "x".repeat(MAX_VALUE_BYTES - 2);
    let many: Map<String, Value> = (0..5).map(|index| (format!("k{index}"), json!(fits))).collect();
    assert_eq!(refused(Value::Object(many)), "storage_full");
    // The shared scope has more room.
    storage.open(ONE, None, 0).unwrap();
    let many = (0..5).map(|index| (format!("k{index}"), json!(fits))).collect();
    storage.write(ONE, None, &many).unwrap();
}

#[test]
fn only_a_storage_key_and_a_tab_id_name_a_scope() {
    let storage = HelperStorage::new(None);
    for helper in ["", "h1", "../x", "H0000000000000000000000000000000A", "com.example.app"] {
        assert_eq!(storage.open(helper, None, 0).unwrap_err().reason, "helper_invalid");
        assert_eq!(storage.delete(helper).unwrap_err().reason, "helper_invalid");
    }
    for tab in ["", "shared", "tab_1", "tab_0000000000000000000000000000000G", "../../x"] {
        assert_eq!(storage.open(ONE, Some(tab), 0).unwrap_err().reason, "tab_invalid");
    }
    // An in-memory session still keeps values for its run, with no folder.
    save(&storage, ONE, Some(TAB_A), json!({"a": 1}));
    assert_eq!(storage.open(ONE, Some(TAB_A), 0).unwrap().directory, None);
    assert_eq!(values(&storage, ONE, Some(TAB_A)), json!({"a": 1}));
}

#[test]
fn a_deleted_helper_leaves_nothing_and_a_late_write_brings_nothing_back() {
    let root = Root::new();
    let storage = root.daemon();
    save(&storage, ONE, Some(TAB_A), json!({"a": 1}));
    save(&storage, ONE, None, json!({"s": 1}));
    save(&storage, TWO, Some(TAB_A), json!({"kept": 1}));
    save(&storage, TWO, None, json!({"kept": 2}));
    for (helper, tab) in [(ONE, Some(TAB_A)), (ONE, None), (TWO, Some(TAB_A)), (TWO, None)] {
        let folder = storage.open(helper, tab, 0).unwrap().directory.unwrap();
        std::fs::write(folder.join("big"), helper).unwrap();
    }
    storage.delete(ONE).unwrap();
    assert!(!root.0.join(FOLDERS).join(ONE).exists());
    for tab in [Some(TAB_A), None] {
        let folder = storage.open(TWO, tab, 0).unwrap().directory.unwrap();
        assert_eq!(std::fs::read_to_string(folder.join("big")).unwrap(), TWO);
    }
    assert_eq!(values(&storage, TWO, None), json!({"kept": 2}));
    let late = storage.write(ONE, Some(TAB_A), &map(json!({"a": 2}))).unwrap_err();
    assert_eq!(late.reason, "not_open");
    assert_eq!(values(&storage, ONE, Some(TAB_A)), json!({}));
    assert_eq!(values(&storage, ONE, None), json!({}));
    assert_eq!(values(&storage, TWO, Some(TAB_A)), json!({"kept": 1}));
}

#[test]
fn the_sweep_ends_only_what_was_unreachable_for_the_whole_grace() {
    let root = Root::new();
    let start = |now: i64, live: &'static [&'static str]| {
        let storage = root.daemon();
        storage.sweep(now, |tab| Ok(live.contains(&tab))).unwrap();
        storage
    };
    let storage = root.daemon();
    save(&storage, ONE, Some(TAB_A), json!({"a": 1}));
    save(&storage, ONE, Some(TAB_B), json!({"b": 1}));
    save(&storage, ONE, None, json!({"s": 1}));
    let folder = storage.open(ONE, Some(TAB_B), 0).unwrap().directory.unwrap();
    let held = |storage: &HelperStorage| {
        let mut tabs: Vec<String> =
            storage.instances().unwrap().into_iter().map(|(_, tab, _)| tab).collect();
        tabs.sort();
        tabs
    };
    // Unreachable at time 10; reachable again before the grace ends: the
    // count starts over.
    assert_eq!(held(&start(10, &[TAB_A])), [TAB_A, TAB_B]);
    assert_eq!(held(&start(20, &[TAB_A, TAB_B])), [TAB_A, TAB_B]);
    assert_eq!(held(&start(30, &[TAB_A])), [TAB_A, TAB_B]);
    assert_eq!(held(&start(10 + ORPHAN_GRACE_MS, &[TAB_A])), [TAB_A, TAB_B]);
    let storage = start(30 + ORPHAN_GRACE_MS, &[TAB_A]);
    assert_eq!(held(&storage), [TAB_A]);
    assert!(!folder.exists());
    assert_eq!(values(&storage, ONE, None), json!({"s": 1}), "shared values have no tab");
    // Once a run: the same daemon does not look again.
    storage.sweep(i64::MAX, |_| panic!("swept twice")).unwrap();
}

/// A power cut can lose a new tab's row after the helper wrote its folder, and
/// the file of values can be lost whole: the folder is still the tab's.
#[test]
fn a_folder_with_no_row_is_kept_as_long_as_any_other() {
    let root = Root::new();
    let storage = root.daemon();
    let folder = storage.open(ONE, Some(TAB_A), 0).unwrap().directory.unwrap();
    std::fs::write(folder.join("notes.db"), "data").unwrap();
    drop(storage);
    for name in [DATABASE.to_string(), format!("{DATABASE}-wal"), format!("{DATABASE}-shm")] {
        let _ = std::fs::remove_file(root.0.join(name));
    }
    let start = |now: i64, live: bool| {
        let storage = root.daemon();
        storage.sweep(now, |_| Ok(live)).unwrap();
        storage
    };
    let storage = start(10, true);
    assert_eq!(storage.open(ONE, Some(TAB_A), 10).unwrap().directory.unwrap(), folder);
    assert_eq!(std::fs::read_to_string(folder.join("notes.db")).unwrap(), "data");
    drop(storage);
    start(20, false);
    start(19 + ORPHAN_GRACE_MS, false);
    assert!(folder.exists());
    start(20 + ORPHAN_GRACE_MS, false);
    assert!(!folder.exists());
}

/// A deleted folder is out of the way at once, and its bytes go soon after,
/// also those a daemon that ended had left.
#[test]
fn deleted_folders_are_emptied() {
    let root = Root::new();
    let storage = root.daemon();
    let folder = storage.open(ONE, None, 0).unwrap().directory.unwrap();
    std::fs::write(folder.join("big"), "data").unwrap();
    let trash = root.0.join(FOLDERS).join(TRASH);
    std::fs::create_dir_all(trash.join("left/over")).unwrap();
    storage.delete(ONE).unwrap();
    assert!(!folder.exists());
    let limit = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while !folder_names(&trash, |_| true).is_empty() {
        assert!(std::time::Instant::now() < limit, "the trash is not emptied");
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}

/// The names beside the values' file, but for SQLite's own `-wal` and `-shm`.
fn files(root: &Root) -> Vec<String> {
    let mut names =
        folder_names(&root.0, |name| !name.ends_with("-wal") && !name.ends_with("-shm"));
    names.sort();
    names
}

/// A session of a build without helper storage has no file: nothing is made
/// until a helper opens its storage, which then starts empty.
#[test]
fn a_session_from_before_helper_storage_starts_empty() {
    let root = Root::new();
    let storage = root.daemon();
    storage.sweep(0, |_| Ok(false)).unwrap();
    storage.retire(&[TAB_A.into()], |_| Ok(false)).unwrap();
    storage.delete(ONE).unwrap();
    assert_eq!(files(&root), Vec::<String>::new());
    assert_eq!(values(&storage, ONE, Some(TAB_A)), json!({}));
    save(&storage, ONE, Some(TAB_A), json!({"count": 1}));
    assert_eq!(values(&root.daemon(), ONE, Some(TAB_A)), json!({"count": 1}));
}

/// An older cmux on a newer one's file: every request is refused with the
/// reason, and no byte of the file or its folders changes.
#[test]
fn a_newer_file_is_refused_and_left_as_it_is() {
    let root = Root::new();
    save(&root.daemon(), ONE, Some(TAB_A), json!({"count": 1}));
    let path = root.0.join(DATABASE);
    let folder = root.0.join(FOLDERS).join(ONE).join(TAB_A);
    std::fs::write(folder.join("large.bin"), "kept").unwrap();
    let newer = Connection::open(&path).unwrap();
    newer.pragma_update(None, "user_version", FORMAT_VERSION + 1).unwrap();
    newer.pragma_update(None, "journal_mode", "DELETE").unwrap();
    drop(newer);
    let before = std::fs::read(&path).unwrap();

    let storage = root.daemon();
    let refused = |refusal: Result<(), Refusal>| {
        assert_eq!(refusal.unwrap_err().reason, "storage_newer");
    };
    refused(storage.open(ONE, Some(TAB_A), 0).map(drop));
    refused(storage.write(ONE, Some(TAB_A), &map(json!({"count": 2}))));
    refused(storage.delete(ONE));
    refused(storage.retire(&[TAB_A.into()], |_| Ok(false)));
    refused(storage.sweep(i64::MAX, |_| Ok(false)));

    assert_eq!(std::fs::read(&path).unwrap(), before);
    assert_eq!(std::fs::read_to_string(folder.join("large.bin")).unwrap(), "kept");
    // The newer cmux finds everything again.
    let newer = Connection::open(&path).unwrap();
    assert_eq!(read_values(&newer, ONE, TAB_A).unwrap(), map(json!({"count": 1})));
}

/// A file SQLite cannot read is kept under another name; helpers save again in
/// a new one, and their folders are still theirs.
#[test]
fn a_damaged_file_is_kept_aside_and_storage_goes_on() {
    for damage in [&b"this is no database, but it is somebody's data"[..], &[0xff; 8192]] {
        let root = Root::new();
        save(&root.daemon(), ONE, Some(TAB_A), json!({"count": 1}));
        let folder = root.0.join(FOLDERS).join(ONE).join(TAB_A);
        std::fs::write(folder.join("large.bin"), "kept").unwrap();
        for suffix in ["-wal", "-shm"] {
            let _ = std::fs::remove_file(root.0.join(format!("{DATABASE}{suffix}")));
        }
        std::fs::write(root.0.join(DATABASE), damage).unwrap();

        let storage = root.daemon();
        storage.sweep(0, |_| Ok(false)).unwrap();
        assert_eq!(values(&storage, ONE, Some(TAB_A)), json!({}));
        save(&storage, ONE, Some(TAB_A), json!({"count": 5}));
        assert_eq!(values(&root.daemon(), ONE, Some(TAB_A)), json!({"count": 5}));
        assert_eq!(std::fs::read_to_string(folder.join("large.bin")).unwrap(), "kept");

        let names = files(&root);
        let aside = names.iter().find(|name| name.contains(".damaged-")).expect("kept aside");
        assert_eq!(std::fs::read(root.0.join(aside)).unwrap(), damage);
        assert_eq!(names.len(), 3, "the folders, the new file and the damaged one: {names:?}");
    }
}

/// The tables as SQLite keeps them, spaces evened out.
fn tables(connection: &Connection) -> Value {
    let mut statement = connection
        .prepare("SELECT name, sql FROM sqlite_master WHERE type = 'table' ORDER BY name")
        .unwrap();
    let rows = statement
        .query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)))
        .unwrap()
        .map(Result::unwrap)
        .map(|(name, sql)| {
            (name, Value::String(sql.split_whitespace().collect::<Vec<_>>().join(" ")))
        });
    Value::Object(rows.collect())
}

/// Each file an older build wrote opens with every value in it, and the
/// writer's shape is the newest fixture's: a changed table ships its fixture.
#[test]
fn cmux_next_persisted_helper_storage() {
    let folder = concat!(env!("CARGO_MANIFEST_DIR"), "/../../persisted-formats/helper-storage");
    for version in 1..=FORMAT_VERSION {
        let text = std::fs::read_to_string(format!("{folder}/v{version}.json")).unwrap();
        let fixture: Value = serde_json::from_str(&text).unwrap();
        let root = Root::new();
        {
            let old = Connection::open(root.0.join(DATABASE)).unwrap();
            for sql in fixture["tables"].as_object().unwrap().values() {
                old.execute_batch(sql.as_str().unwrap()).unwrap();
            }
            for scope in fixture["scopes"].as_array().unwrap() {
                old.execute(
                    "INSERT INTO scopes(helper, instance, created_ms, orphaned_ms) VALUES(?1, ?2, ?3, ?4)",
                    params![
                        scope["helper"].as_str(),
                        scope["instance"].as_str(),
                        scope["created_ms"].as_i64(),
                        scope["orphaned_ms"].as_i64()
                    ],
                )
                .unwrap();
            }
            for entry in fixture["entries"].as_array().unwrap() {
                old.execute(
                    "INSERT INTO entries(helper, instance, key, value) VALUES(?1, ?2, ?3, ?4)",
                    params![
                        entry["helper"].as_str(),
                        entry["instance"].as_str(),
                        entry["key"].as_str(),
                        entry["value"].as_str()
                    ],
                )
                .unwrap();
            }
            old.pragma_update(None, "user_version", version).unwrap();
        }
        let storage = root.daemon();
        assert_eq!(values(&storage, ONE, Some(TAB_A)), json!({"presses": 3, "checked": true}));
        assert_eq!(values(&storage, ONE, None), json!({"choice": "Gamma"}));
        assert_eq!(values(&storage, TWO, Some(TAB_B)), json!({}));
        if version == FORMAT_VERSION {
            let written = Root::new();
            save(&written.daemon(), ONE, None, json!({"key": 1}));
            let written = Connection::open(written.0.join(DATABASE)).unwrap();
            assert_eq!(tables(&written), fixture["tables"]);
            let stamped: u32 =
                written.query_row("PRAGMA user_version", [], |row| row.get(0)).unwrap();
            assert_eq!(stamped, FORMAT_VERSION);
        }
    }
}
