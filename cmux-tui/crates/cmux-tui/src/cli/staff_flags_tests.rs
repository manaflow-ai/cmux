use std::collections::BTreeMap;

use cmux_cloud_api::me_flags::{MeFlagDefinition, MeFlagsResponse};
use serde_json::{Value, json};

use super::{Command, Verb, format_table, parse, resolve_token_source};

fn sv(items: &[&str]) -> Vec<String> {
    items.iter().map(|s| (*s).to_owned()).collect()
}

#[test]
fn parses_ls_set_unset_reset_and_options() {
    assert_eq!(
        parse(&sv(&["ls", "--team", "team_123"])).unwrap(),
        Command(Verb::List, Some("team_123".into()), None)
    );
    assert_eq!(
        parse(&sv(&["set", "cloud_backend=v3"])).unwrap().0,
        Verb::Set("cloud_backend".into(), json!("v3"))
    );
    assert_eq!(
        parse(&sv(&["set", "cloud_v3_cow_branch=true"])).unwrap().0,
        Verb::Set("cloud_v3_cow_branch".into(), json!(true))
    );
    assert_eq!(
        parse(&sv(&["set", "cloud_v3_cow_branch", "false"])).unwrap().0,
        Verb::Set("cloud_v3_cow_branch".into(), json!(false))
    );
    assert_eq!(
        parse(&sv(&["unset", "cloud_backend"])).unwrap().0,
        Verb::Unset("cloud_backend".into())
    );
    assert_eq!(parse(&sv(&["reset"])).unwrap().0, Verb::Reset);
    assert_eq!(parse(&sv(&["--help"])).unwrap().0, Verb::Help);
}

#[test]
fn rejects_bad_keys_values_and_options() {
    assert!(parse(&sv(&["set", "missing_equals"])).is_err());
    assert!(parse(&sv(&["set", "bad/key=true"])).is_err());
    assert!(parse(&sv(&["set", "cloud_backend="])).is_err());
    assert!(parse(&sv(&["set", "cloud_backend", "   "])).is_err());
    assert!(parse(&sv(&["unset"])).is_err());
    assert!(parse(&sv(&["ls", "--team", "bad team"])).is_err());
    assert!(parse(&sv(&["bogus"])).is_err());
}

#[test]
fn formats_staff_and_non_staff_tables_safely() {
    let mut effective = BTreeMap::new();
    effective.insert("cloud_backend".into(), json!("v3"));
    effective.insert("cloud_v3_cow_branch".into(), json!(false));
    let mut overrides = BTreeMap::new();
    overrides.insert("cloud_backend".into(), json!("v3"));
    let mut sources = BTreeMap::new();
    sources.insert("cloud_backend".into(), "personal_override".into());
    sources.insert("cloud_v3_cow_branch".into(), "kill_switch".into());

    let staff = MeFlagsResponse {
        effective: effective.clone(),
        staff_eligible: true,
        personal_overrides: overrides.clone(),
        definitions: vec![
            MeFlagDefinition {
                key: "cloud_backend".into(),
                flag_type: "enum".into(),
                allowed_values: vec!["v1".into(), "v3".into()],
                default_value: json!("v1"),
                description: Some("Cloud backend".into()),
                staff_overridable: true,
            },
            MeFlagDefinition {
                key: "cloud_v3_cow_branch".into(),
                flag_type: "boolean".into(),
                allowed_values: vec![],
                default_value: Value::Bool(false),
                description: Some("CoW branching".into()),
                staff_overridable: true,
            },
        ],
        sources: Some(sources),
    };
    let table = format_table(&staff);
    assert!(table.contains("FLAG"));
    assert!(table.contains("personal_override"));
    assert!(table.contains("kill_switch"));
    assert!(!table.contains("staff-only"));

    let non_staff = MeFlagsResponse {
        effective,
        staff_eligible: false,
        personal_overrides: overrides,
        definitions: staff.definitions,
        sources: Some(BTreeMap::from([("cloud_backend".into(), "personal_override".into())])),
    }
    .normalized();
    let table = format_table(&non_staff);
    assert!(!table.contains("personal_override"));
    assert!(table.contains("staff-only"));
}

#[test]
fn env_pat_token_fails_closed_without_app_fallback() {
    let err = resolve_token_source(&|k| {
        (k == "CMUX_CLOUD_ACCESS_TOKEN").then(|| "cmux_pat_secret".into())
    })
    .unwrap_err();
    assert_eq!(err.0, "auth.no_token");
    assert!(err.1.contains("cmux_pat_"));
    assert!(
        resolve_token_source(&|k| (k == "CMUX_CLOUD_ACCESS_TOKEN").then(|| "eyJ_human".into()))
            .is_ok()
    );
    assert!(resolve_token_source(&|_| None).is_ok());
}
