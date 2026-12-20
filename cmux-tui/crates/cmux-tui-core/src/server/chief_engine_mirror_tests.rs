use super::*;

fn engine(harness: Option<&str>, model: Option<&str>, effort: Option<&str>) -> Engine {
    Engine {
        harness: harness.map(str::to_owned),
        model: model.map(str::to_owned),
        effort: effort.map(str::to_owned),
    }
}

#[test]
fn the_default_chief_uses_the_chief_home_root_and_another_its_brain_home() {
    let home = Path::new("/h");
    assert_eq!(
        engine_file(DEFAULT_CHIEF, Some(home), None),
        Some(PathBuf::from("/h/optchat/engine.json"))
    );
    assert_eq!(
        engine_file(DEFAULT_CHIEF, None, Some(Path::new("/x/optchat/tools.sock"))),
        Some(PathBuf::from("/x/optchat/engine.json"))
    );
    let other = "agent_01ABCDEFGHJKMNPQRSTVWXYZ12";
    assert_eq!(
        engine_file(other, Some(home), None),
        Some(crate::chief_brains::brain_home(home, other).join("optchat/engine.json"))
    );
    assert_eq!(engine_file(other, None, None), None);
}

#[test]
fn changing_the_turn_harness_drops_its_speed_and_keeps_the_independent_compactor() {
    let mut existing = Map::new();
    existing.insert("harness".into(), "codex".into());
    existing.insert("model".into(), "gpt-5".into());
    existing.insert("compactor_harness".into(), "claude".into());
    existing.insert("speed".into(), "fast".into());
    existing.insert("compactor_model".into(), "direct:morph-ultra/morph-dsv41flash".into());
    existing.insert("compactor_speed".into(), "fast".into());
    let same = merged(Some(existing.clone()), &engine(Some("codex"), Some("gpt-6.3-astra"), None));
    assert_eq!(same.get("speed"), Some(&Value::from("fast")));
    let file = merged(Some(existing), &engine(Some("claude-sr2"), None, Some("high")));
    assert_eq!(file.get("harness"), Some(&Value::from("claude-sr2")));
    assert_eq!(file.get("model"), None, "an unset field is the brain default");
    assert_eq!(file.get("effort"), Some(&Value::from("high")));
    assert_eq!(file.get("compactor_harness"), Some(&Value::from("claude")));
    assert_eq!(file.get("speed"), None);
    assert_eq!(
        file.get("compactor_model"),
        Some(&Value::from("direct:morph-ultra/morph-dsv41flash"))
    );
    assert_eq!(file.get("compactor_speed"), Some(&Value::from("fast")));
}

#[test]
fn write_makes_an_owner_only_file_the_brain_parses() {
    let dir =
        std::env::temp_dir().join(format!("cmux-engine-mirror-{}-{}", std::process::id(), line!()));
    let path = dir.join("optchat").join("engine.json");
    write(&path, &engine(Some("opencode"), Some("byo/llama"), None)).expect("write");
    let value: Value = serde_json::from_slice(&std::fs::read(&path).expect("read")).expect("json");
    assert_eq!(value["harness"], "opencode");
    assert_eq!(value["model"], "byo/llama");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&path).expect("meta").permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
    }
    let _ = std::fs::remove_dir_all(&dir);
}
