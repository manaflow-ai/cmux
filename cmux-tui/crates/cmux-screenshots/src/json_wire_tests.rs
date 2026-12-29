use super::*;
use crate::detect::{Origin, Source};
use crate::pane::SourcesPlan;
use crate::rule::ScanRule;
use crate::settings::SettingsFormat;
use crate::tools::Tool;
use serde_json::{Value, json};
use std::collections::BTreeSet;

#[test]
fn encoders_match_serde_json_value_byte_for_byte() {
    let sources = vec![Source {
        id: "src\"1\\\n\x01".into(),
        folder: "/tmp/a\tb/c\r".into(),
        origin: Origin::Tool(Tool::CleanShotX),
        rule: ScanRule {
            kinds: 3,
            extra_image_extensions: vec!["snagx".into()],
            name_prefixes: vec!["Screen \"Shot\"".into()],
            depth: 2,
            folder_prefix: Some("m_".into()),
        },
    }];
    let expected = json!([{
        "id": sources[0].id,
        "folder": sources[0].folder,
        "origin": "tool",
        "tool": Tool::CleanShotX.raw(),
        "toolName": Tool::CleanShotX.display_name(),
        "acceptsDrops": sources[0].accepts_drops(),
        "rule": {
            "kinds": 3,
            "extraImageExtensions": ["snagx"],
            "namePrefixes": ["Screen \"Shot\""],
            "depth": 2,
            "folderPrefix": "m_",
        }
    }])
    .to_string();
    assert_eq!(encode_sources_json(&sources), expected);

    let plan = SourcesPlan {
        changed: true,
        removed: vec!["a".into()],
        read: vec!["b".into(), "c".into()],
    };
    assert_eq!(
        encode_set_sources_plan(&plan),
        json!({"changed": true, "removed": ["a"], "read": ["b", "c"]}).to_string()
    );

    let unreadable: BTreeSet<&str> = ["u2", "u1"].into_iter().collect();
    let watched = vec!["/a".into(), "/b".into()];
    assert_eq!(
        encode_pane_state(true, false, &unreadable, Some(&watched)),
        json!({"listing": true, "accessMissing": false, "unreadable": ["u1", "u2"], "watched": ["/a", "/b"]}).to_string()
    );
    assert_eq!(encode_change_rescan("s1"), json!({"rescan": "s1"}).to_string());
    assert_eq!(
        encode_change_look("s1", true, &watched),
        json!({"source": "s1", "relist": true, "paths": ["/a", "/b"]}).to_string()
    );
    assert_eq!(
        encode_walk_result(&watched, false),
        json!({"folders": ["/a", "/b"], "readable": false}).to_string()
    );
}

#[test]
fn streaming_parsers_handle_escapes_surrogates_duplicates_and_errors() {
    // UTF-16 surrogate pair for U+1F4F7 (camera emoji) + duplicate key last-wins
    let json = r#"{"k":"old","nested":{"x":[1,-2.5e+3,true,false,null]},"k":"cam \uD83D\uDCF7\n"}"#;
    assert_eq!(SettingsFormat::Json.value("k", json), Some("cam \u{1F4F7}\n".into()));
    // Invalid lone surrogate rejected
    assert_eq!(SettingsFormat::Json.value("k", r#"{"k":"\uD83D"}"#), None);
    // Trailing garbage rejected
    assert_eq!(SettingsFormat::Json.value("k", r#"{"k":"ok"} trailing"#), None);
    // Duplicate key overwritten by non-string yields None
    assert_eq!(SettingsFormat::Json.value("k", r#"{"k":"ok","k":42}"#), None);

    // parse_rule_json matches Value semantics on objects, non-objects, and junk
    let rule = parse_rule_json(
        r#"{"kinds":2,"extraImageExtensions":["SNAGX",123,"Ü"],"depth":3,"folderPrefix":"p_"}"#,
    )
    .unwrap();
    assert_eq!(rule.kinds, 2);
    assert_eq!(rule.extra_image_extensions, vec!["snagx", "ü"]);
    assert_eq!(rule.depth, 3);
    assert_eq!(rule.folder_prefix.as_deref(), Some("p_"));
    assert_eq!(parse_rule_json("[]"), Some(ScanRule::default()));
    assert_eq!(parse_rule_json("nope"), None);

    // parse_string_preferences matches sorted BTreeMap order and ignores non-strings
    let prefs = parse_string_preferences(r#"{"z":"last","n":123,"a":"first","z":"win"}"#);
    assert_eq!(prefs, vec![("a".into(), "first".into()), ("z".into(), "win".into())]);
    assert!(parse_string_preferences(r#"{"a":"x""#).is_empty());

    // parse_json_strings skips non-strings and rejects malformed JSON
    assert_eq!(parse_json_strings(r#"["a", 1, null, "b"]"#), vec!["a", "b"]);
    assert!(parse_json_strings(r#"["a", bad]"#).is_empty());

    // parse_pane_sources_json matches Value semantics
    let raw =
        r#"[{"id":"s1","folder":"/f","acceptsDrops":true,"rule":{"depth":1}},{"id":"no-folder"}]"#;
    let parsed = parse_pane_sources_json(raw);
    assert_eq!(parsed.len(), 1);
    assert_eq!(parsed[0].id, "s1");
    assert!(parsed[0].accepts_drops);
    assert_eq!(parsed[0].rule.depth, 1);

    // Sanity check push_json_str round-trips through serde_json::from_str
    let mut buf = String::new();
    let tricky = "hello \"world\" \\ \x00\x08\x0c\n\r\t\x1f café 📷";
    push_json_str(&mut buf, tricky);
    let roundtrip: Value = serde_json::from_str(&buf).unwrap();
    assert_eq!(roundtrip, Value::String(tricky.into()));
}
