use super::*;

fn project(text: &str) -> cmux_config::project::ProjectLayer {
    cmux_config::project::ProjectLayer::from_text(
        Path::new("/p"),
        text,
        cmux_config::Schema::embedded(),
    )
}

fn cache(settings: &Settings) -> Option<Value> {
    match settings {
        Settings::Parsed(doc) => value(doc, "agents.promptCache"),
        _ => None,
    }
}

#[test]
fn a_project_value_wins_over_the_users_but_not_a_managed_one() {
    let layer = project(r#"{"agents": {"promptCache": "5m"}, "appearance": {"theme": "x"}}"#);
    let user = || Settings::Parsed(serde_json::json!({"agents": {"promptCache": "1h"}, "a": 1}));
    let merged = overlay(user(), &layer, &|_| false);
    assert_eq!(cache(&merged), Some(Value::from("5m")));
    let Settings::Parsed(doc) = &merged else { panic!() };
    assert_eq!(doc["a"], 1, "the user's other keys stay");
    assert_eq!(value(doc, "appearance.theme"), None, "a key that is not per project is ignored");
    let managed = overlay(user(), &layer, &|key| key == "agents.promptCache");
    assert_eq!(cache(&managed), Some(Value::from("1h")));
    let missing = overlay(Settings::Missing, &layer, &|_| false);
    assert_eq!(cache(&missing), Some(Value::from("5m")));
    let broken = overlay(Settings::Unreadable("bad".into()), &layer, &|_| false);
    assert!(matches!(broken, Settings::Unreadable(_)));
}

#[test]
fn with_no_home_the_settings_path_stays_relative() {
    assert_eq!(
        path_from(|_| None, || None),
        PathBuf::from(".config").join(cmux_config::NEXT_DIR).join("cmux-next.json")
    );
}

#[test]
fn home_and_override_resolve_as_cmux_config_does() {
    let home = |name: &str| (name == "HOME").then(|| OsString::from("/h"));
    assert_eq!(
        path_from(home, || None),
        PathBuf::from("/h/.config").join(cmux_config::NEXT_DIR).join("cmux-next.json")
    );
    let fallback = path_from(|_| None, || Some(PathBuf::from("/d")));
    assert_eq!(
        fallback,
        PathBuf::from("/d/.config").join(cmux_config::NEXT_DIR).join("cmux-next.json")
    );
    let over = |name: &str| match name {
        "HOME" => Some(OsString::from("/h")),
        CONFIG_OVERRIDE => Some(OsString::from("~/t.json")),
        _ => None,
    };
    assert_eq!(path_from(over, || None), PathBuf::from("/h/t.json"));
}

/// The settings file's last parse is kept while the file is unchanged, and never past a change:
/// a write in place of the same length (its times kept) and an atomic replace each read anew, and a
/// file written within the last two seconds is never kept (a second write in the same clock tick
/// could keep its times).
#[cfg(unix)]
#[test]
fn the_kept_parse_follows_every_change_of_the_file() {
    let dir = std::env::temp_dir().join(format!("acpmux-settings-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("cmux-next.json");
    let old = std::time::SystemTime::now() - std::time::Duration::from_secs(60);
    let write = |text: &str| {
        std::fs::write(&path, text).unwrap();
        std::fs::File::options().write(true).open(&path).unwrap().set_modified(old).unwrap();
    };
    let stamp = || Stamp::of(&std::fs::metadata(&path).unwrap());
    // Its change time is now (a time set back does not reach it): a stamp of then, as a file
    // left alone for a minute has.
    let aged = |s: Stamp| Stamp { changed: (s.changed.0 - 60, s.changed.1), ..s };
    let mut kept = Parsed(None);

    write(r#"{"a": 1}"#);
    kept.put(path.clone(), stamp(), &serde_json::json!({"a": 1}));
    assert_eq!(
        kept.get(&path, stamp()),
        None,
        "a time set back, its change time fresh, is not kept"
    );
    kept.put(path.clone(), aged(stamp()), &serde_json::json!({"a": 1}));
    assert_eq!(
        kept.get(&path, aged(stamp())),
        Some(serde_json::json!({"a": 1})),
        "an unchanged file"
    );
    assert_eq!(kept.get(&dir.join("other.json"), aged(stamp())), None, "another file");

    // The same length, its modification time put back: its change time still moved.
    std::thread::sleep(std::time::Duration::from_millis(20));
    write(r#"{"a": 2}"#);
    assert_eq!(kept.get(&path, aged(stamp())), None, "a write in place of the same length");

    kept.put(path.clone(), aged(stamp()), &serde_json::json!({"a": 2}));
    let replaced = dir.join("next.json");
    std::fs::write(&replaced, r#"{"a": 3}"#).unwrap();
    std::fs::File::options().write(true).open(&replaced).unwrap().set_modified(old).unwrap();
    std::fs::rename(&replaced, &path).unwrap();
    assert_eq!(kept.get(&path, aged(stamp())), None, "an atomic replace");

    std::fs::write(&path, r#"{"a": 4}"#).unwrap();
    kept.put(path.clone(), stamp(), &serde_json::json!({"a": 4}));
    assert_eq!(kept.get(&path, stamp()), None, "a file written just now is read again");
    let _ = std::fs::remove_dir_all(&dir);
}
