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

#[test]
#[cfg(unix)]
fn a_legacy_profile_seeds_once_without_overwriting_a_subsequent_choice() {
    use std::os::unix::fs::PermissionsExt;
    let home = std::env::temp_dir().join(format!("chief-profile-{}", uuid::Uuid::new_v4()));
    let path = home.join("optchat/engine.json");
    Engine::default().seed_if_missing(&home).unwrap();
    assert!(!path.exists());
    let profile = engine(Some("codex"), Some("astra"), Some("high"));
    profile.seed_if_missing(&home).unwrap();
    let saved = std::fs::read(&path).unwrap();
    assert_eq!(serde_json::from_slice::<Engine>(&saved).unwrap(), profile);
    assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    let next = br#"{"harness":"pi","compactor_model":"independent"}"#;
    std::fs::write(&path, next).unwrap();
    profile.seed_if_missing(&home).unwrap();
    assert_eq!(std::fs::read(&path).unwrap(), next);
    std::fs::remove_dir_all(home).unwrap();
}

#[test]
#[cfg(unix)]
fn a_legacy_profile_preserves_an_existing_compactor_while_seeding_its_turn_route() {
    let home = std::env::temp_dir().join(format!("chief-profile-{}", uuid::Uuid::new_v4()));
    let path = home.join("optchat/engine.json");
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(
        &path,
        br#"{"compactor_harness":"claude","compactor_model":"independent","extra":7}"#,
    )
    .unwrap();
    let profile = engine(Some("codex"), Some("astra"), Some("high"));
    profile.seed_if_missing(&home).unwrap();
    let saved: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(saved["harness"], "codex");
    assert_eq!(saved["model"], "astra");
    assert_eq!(saved["effort"], "high");
    assert_eq!(saved["compactor_harness"], "claude");
    assert_eq!(saved["compactor_model"], "independent");
    assert_eq!(saved["extra"], 7);
    std::fs::remove_dir_all(home).unwrap();
}
