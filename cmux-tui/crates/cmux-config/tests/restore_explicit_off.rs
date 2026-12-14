//! T45 turned `mobile.siteDataHandoff` and `mobile.startFromPhone` on by default. Before it, an "off"
//! equal to the old default left no key in the file, so the first owner of a T45 build gives it back
//! from the settings history, once (`migrations::explicit_off`, ledger id `t45:restore-explicit-off`).

use std::path::PathBuf;

use cmux_config::history::history_file_name;
use cmux_config::managed::FixedManagedReader;
use cmux_config::migrations::explicit_off::{ID, T45_AT_MS};
use cmux_config::migrations::once::Ledger;
use cmux_config::{ConfigStore, HistoryEntry, ManagedPreferences};
use serde_json::{Value, json};

const HOUR_MS: u64 = 3_600_000;

struct Dirs(PathBuf);

impl Dirs {
    fn new(name: &str) -> Dirs {
        let root =
            std::env::temp_dir().join(format!("cmux-explicit-off-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(root.join("state")).unwrap();
        Dirs(root)
    }
    fn config(&self) -> PathBuf {
        self.0.join("cmux-next.json")
    }
    fn state(&self) -> PathBuf {
        self.0.join("state")
    }
    fn open(&self) -> ConfigStore {
        let reader = Box::new(FixedManagedReader(ManagedPreferences::default()));
        ConfigStore::open(self.config(), None, Some(self.state()), reader)
    }
    fn write(&self, file: &Value) {
        std::fs::write(self.config(), serde_json::to_string_pretty(file).unwrap()).unwrap();
    }
    fn file(&self) -> Value {
        serde_json::from_str(&std::fs::read_to_string(self.config()).unwrap()).unwrap()
    }
    /// The history as an owner wrote it: each entry holds the file's text before its change.
    fn history(&self, befores: &[(u64, &str)]) {
        let mut text = String::new();
        for (index, (at, before)) in befores.iter().enumerate() {
            let entry = HistoryEntry {
                revision: index as u64 + 1,
                at: *at,
                origin: "user".into(),
                keys: Vec::new(),
                before: (*before).into(),
                undoes: None,
            };
            text.push_str(&serde_json::to_string(&entry).unwrap());
            text.push('\n');
        }
        std::fs::write(self.state().join(history_file_name(&self.config())), text).unwrap();
    }
    /// A migration ledger an owner of an earlier build left (it ran at `at_ms`).
    fn earlier_owner(&self, at_ms: u64) {
        let mut ledger = Ledger::default();
        ledger.record("remove:example.retired".into(), false, at_ms / 1000);
        ledger.write(&self.state()).unwrap();
    }
    fn ledger(&self) -> Ledger {
        Ledger::read(&self.state())
    }
}

impl Drop for Dirs {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn mobile(file: &Value, key: &str) -> Option<Value> {
    file.get("mobile").and_then(|mobile| mobile.get(key)).cloned()
}

const OTHER: &str = r#"{"mobile": {"allowIPhoneConnections": true}}"#;

#[test]
fn an_off_the_history_shows_comes_back_as_an_exact_false() {
    let dirs = Dirs::new("turned-off");
    let on = r#"{"mobile": {"allowIPhoneConnections": true, "siteDataHandoff": true, "startFromPhone": true}}"#;
    // Created, then both turned on, then both turned off (the off removed their keys).
    dirs.history(&[
        (T45_AT_MS - 3 * HOUR_MS, ""),
        (T45_AT_MS - 2 * HOUR_MS, OTHER),
        (T45_AT_MS - HOUR_MS, on),
    ]);
    dirs.write(&json!({"mobile": {"allowIPhoneConnections": true}}));

    let store = dirs.open();
    let file = dirs.file();
    assert_eq!(mobile(&file, "siteDataHandoff"), Some(json!(false)));
    assert_eq!(mobile(&file, "startFromPhone"), Some(json!(false)));
    assert_eq!(
        mobile(&file, "allowIPhoneConnections"),
        Some(json!(true)),
        "the rest of the file stays"
    );
    assert!(dirs.ledger().applied.get(ID).is_some_and(|recorded| recorded.moved));
    // The restore is one change of its own in the history: Settings' Undo takes it back.
    let newest = store.history().into_iter().next().unwrap();
    assert!(newest.keys.iter().any(|key| key == "mobile.siteDataHandoff"), "{:?}", newest.keys);
}

#[test]
fn an_on_or_a_key_never_changed_keeps_the_t45_default() {
    let dirs = Dirs::new("not-off");
    // Site data handoff: an explicit off taken out (on, after T45). Start from phone: never in the file,
    // over a history that starts with the file's creation, so nothing about it was lost.
    dirs.history(&[
        (T45_AT_MS - 2 * HOUR_MS, ""),
        (
            T45_AT_MS + HOUR_MS,
            r#"{"mobile": {"allowIPhoneConnections": true, "siteDataHandoff": false}}"#,
        ),
    ]);
    dirs.write(&json!({"mobile": {"allowIPhoneConnections": true}}));

    dirs.open();
    let file = dirs.file();
    assert_eq!(mobile(&file, "siteDataHandoff"), None);
    assert_eq!(mobile(&file, "startFromPhone"), None);
    assert!(dirs.ledger().applied.get(ID).is_some_and(|recorded| !recorded.moved));
}

#[test]
fn a_hand_written_false_is_left_as_written() {
    let dirs = Dirs::new("hand-written");
    dirs.history(&[
        (T45_AT_MS - HOUR_MS, ""),
        (T45_AT_MS - HOUR_MS / 2, r#"{"mobile": {"siteDataHandoff": true}}"#),
    ]);
    let text =
        "{\n  // mine\n  \"mobile\": {\"siteDataHandoff\": false, \"startFromPhone\": false}\n}\n";
    std::fs::write(dirs.config(), text).unwrap();

    dirs.open();
    assert_eq!(std::fs::read_to_string(dirs.config()).unwrap(), text);
    assert!(dirs.ledger().applied.get(ID).is_some_and(|recorded| !recorded.moved));
}

#[test]
fn it_runs_once() {
    let dirs = Dirs::new("once");
    dirs.history(&[
        (T45_AT_MS - 2 * HOUR_MS, ""),
        (T45_AT_MS - HOUR_MS, r#"{"mobile": {"siteDataHandoff": true}}"#),
    ]);
    dirs.write(&json!({"mobile": {"allowIPhoneConnections": true}}));
    dirs.open();
    assert_eq!(mobile(&dirs.file(), "siteDataHandoff"), Some(json!(false)));

    // The person turns it on again by taking the key out by hand; the next owner leaves that alone.
    dirs.write(&json!({"mobile": {"allowIPhoneConnections": true}}));
    dirs.open();
    assert_eq!(mobile(&dirs.file(), "siteDataHandoff"), None);
}

#[test]
fn an_upgrade_the_history_cannot_explain_keeps_site_data_handoff_off() {
    // No history (the file is older than it) and a history cut to its newest entries: an owner ran before
    // T45, so site data handoff was off for this person unless the file says otherwise.
    for (name, history) in
        [("no-history", Vec::new()), ("cut-history", vec![(T45_AT_MS - HOUR_MS, OTHER)])]
    {
        let dirs = Dirs::new(name);
        if history.is_empty() {
            dirs.earlier_owner(T45_AT_MS - 24 * HOUR_MS);
        } else {
            dirs.history(&history);
        }
        dirs.write(&json!({"mobile": {"allowIPhoneConnections": true}}));

        dirs.open();
        let file = dirs.file();
        assert_eq!(mobile(&file, "siteDataHandoff"), Some(json!(false)), "{name}");
        assert_eq!(
            mobile(&file, "startFromPhone"),
            None,
            "{name}: start from phone keeps the T45 default"
        );
    }
}

#[test]
fn a_new_install_keeps_the_t45_defaults() {
    // A file the app wrote before any owner ran, and one whose history began after T45: nothing on this
    // Mac ran with the old defaults.
    for (name, history) in
        [("first-open", Vec::new()), ("after-t45", vec![(T45_AT_MS + HOUR_MS, OTHER)])]
    {
        let dirs = Dirs::new(name);
        dirs.history(&history);
        dirs.write(&json!({"mobile": {"allowIPhoneConnections": true}}));

        dirs.open();
        let file = dirs.file();
        assert_eq!(mobile(&file, "siteDataHandoff"), None, "{name}");
        assert_eq!(mobile(&file, "startFromPhone"), None, "{name}");
        assert!(
            dirs.ledger().has(ID),
            "{name}: recorded, so a later change is never read as an old one"
        );
    }
}

#[test]
fn no_settings_folder_is_created_for_it() {
    // Before the first save the settings folder itself may be missing (~/.config/cmux on a new install); the
    // config lock file would create it.
    let dirs = Dirs::new("no-folder");
    dirs.earlier_owner(T45_AT_MS - 24 * HOUR_MS);
    let config = dirs.0.join("config").join("cmux").join("cmux-next.json");
    let reader = Box::new(FixedManagedReader(ManagedPreferences::default()));
    ConfigStore::open(config, None, Some(dirs.state()), reader);
    assert!(!dirs.0.join("config").exists(), "the restore created the settings folder");
    assert!(dirs.ledger().has(ID));
}

#[test]
fn no_settings_file_is_created_for_it() {
    let dirs = Dirs::new("no-file");
    dirs.earlier_owner(T45_AT_MS - 24 * HOUR_MS);
    dirs.open();
    assert!(!dirs.config().exists());
    assert!(dirs.ledger().has(ID));
}
