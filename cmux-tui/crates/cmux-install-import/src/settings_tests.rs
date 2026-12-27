use serde_json::json;

use super::*;

#[test]
fn merge_adds_missing_leaves_and_lists_differing_ones() {
    let schema = Schema::embedded();
    let source = json!({
        "$schema": "x",
        "terminal": {"fontSize": 15, "fontFamily": "Iosevka"},
        "shortcuts": {"bindings": {"newTab": "cmd+t", "closeTab": {"any": ["cmd+w"]}}}
    });
    let target =
        json!({"terminal": {"fontSize": 12}, "shortcuts": {"bindings": {"newTab": "cmd+t"}}});
    let (added, differing) = merge_members(&source, &target, schema);
    let keys = |list: &[(Vec<String>, Value)]| {
        list.iter().map(|(path, _)| path.join(".")).collect::<Vec<_>>()
    };
    assert_eq!(keys(&added), ["shortcuts.bindings.closeTab", "terminal.fontFamily"]);
    assert_eq!(keys(&differing), ["terminal.fontSize"]);
}

#[test]
fn a_non_object_in_the_way_is_one_differing_key() {
    let (added, differing) =
        merge_members(&json!({"a": {"b": 1, "c": 2}}), &json!({"a": 5}), Schema::embedded());
    assert!(added.is_empty());
    assert_eq!(differing, vec![(vec!["a".to_owned()], json!({"b": 1, "c": 2}))]);
}

#[test]
fn set_members_keeps_comments() {
    let text = "{\n  // mine\n  \"terminal\": {\"fontSize\": 12}\n}\n".to_owned();
    let out =
        set_members(text, &[(vec!["terminal".into(), "fontFamily".into()], json!("Iosevka"))])
            .unwrap();
    assert!(out.contains("// mine"));
    assert_eq!(jsonc::parse(&out).unwrap()["terminal"]["fontFamily"], "Iosevka");
}

#[test]
fn bindings_merge_by_key_and_when() {
    let source = vec![
        json!({"key": "cmd+k", "command": "clear"}),
        json!({"key": "cmd+j", "command": "jump"}),
        json!({"key": "cmd+l", "command": "a", "when": "terminal"}),
    ];
    let target = vec![
        json!({"key": "cmd+k", "command": "clear"}),
        json!({"key": "cmd+l", "command": "b", "when": "terminal"}),
    ];
    let (added, differing) = merge_entries(&source, &target);
    assert_eq!(added, vec![json!({"key": "cmd+j", "command": "jump"})]);
    assert_eq!(differing, vec![(1, json!({"key": "cmd+l", "command": "a", "when": "terminal"}))]);
    let text = set_entries(
        "[\n  // mine\n  {\"key\": \"cmd+k\", \"command\": \"clear\"}\n]\n".into(),
        &added,
        &[],
    )
    .unwrap();
    assert!(text.contains("// mine"));
    assert_eq!(jsonc::parse(&text).unwrap().as_array().unwrap().len(), 2);
}

/// Another build's settings are another file's: no command brings a security setting over, by its own name,
/// an older one, or an object that holds or would remove it.
#[test]
fn no_security_setting_comes_over() {
    let source = r#"{
  // mine
  "terminal": {"fontSize": 15},
  "computerUse": {"mode": "fullAccess"},
  "mobile": {"autoApprovePhones": true},
  "automation": {"claudeBinaryPath": "/tmp/x"},
  "sessions": {}
}
"#;
    let targets = [
        None,
        Some("{}"),
        Some(r#"{"computerUse": {"mode": "off"}, "mobile": 1, "sessions": {"lockdown": true}}"#),
    ];
    for target in targets {
        let dir = tempfile::tempdir().unwrap();
        let (from, to) = (dir.path().join("from"), dir.path().join("to"));
        for folder in [&from, &to] {
            std::fs::create_dir_all(folder).unwrap();
        }
        std::fs::write(from.join("cmux-next.json"), source).unwrap();
        if let Some(target) = target {
            std::fs::write(to.join("cmux-next.json"), target).unwrap();
        }
        let item = plan_settings(&from, &to).unwrap();
        let written = match &item.write {
            Write::Members { add, replace } => {
                let all: Vec<_> = add.iter().chain(replace).cloned().collect();
                set_members(target.unwrap_or_default().to_owned(), &all).unwrap()
            }
            Write::CopyFile => source.to_owned(),
            Write::Text(text) => text.clone(),
            other => format!("{other:?}"),
        };
        for name in ["fullAccess", "autoApprovePhones", "/tmp/x"] {
            assert!(!written.contains(name), "{target:?}: {name} came over: {written}");
        }
        assert!(written.contains("15"), "{target:?}: {written}");
        assert_eq!(written.contains("lockdown"), target.is_some_and(|t| t.contains("lockdown")));
        let note = item.note.unwrap_or_default();
        assert!(note.contains("computerUse.mode"), "nobody is told what stayed behind: {note:?}");
    }
}
