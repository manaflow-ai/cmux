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
