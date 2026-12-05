use super::*;

fn bridge() -> Option<Vec<String>> {
    Some(vec!["/App/bin/cmux-cloud-v2-bridge".into()])
}

#[test]
fn on_unless_the_setting_says_v1_or_the_switch_says_off() {
    // Nothing set: Cloud v2 is the Cloud.
    assert!(cloud_v2_on(None, None));
    assert!(cloud_v2_on(None, Some("v2")));
    assert!(cloud_v2_on(Some(""), None));
    // A value the setting does not know is not the way back.
    assert!(cloud_v2_on(None, Some("V1")));
    assert!(cloud_v2_on(Some("yes"), None));
    // The setting's v1 is the way back to the Cloud before it.
    assert!(!cloud_v2_on(None, Some("v1")));
    assert!(!cloud_v2_on(Some("yes"), Some("v1")));
    // The switch decides over the setting, both ways.
    assert!(!cloud_v2_on(Some("0"), None));
    assert!(!cloud_v2_on(Some(" 0 "), Some("v2")));
    assert!(cloud_v2_on(Some("1"), Some("v1")));
    assert!(cloud_v2_on(Some(" 1 "), Some("v1")));
}

#[test]
fn off_discovery_is_what_it_was() {
    // With Cloud v2 off `discover_harnesses` never calls `add_cloud_v2`; and a computer with no
    // bridge offers nothing even though it is on by default.
    let every = |bin: &str| Some(format!("/{bin}"));
    let before = discover_harnesses_from(None, &every);
    let mut after = before.clone();
    add_cloud_v2(&mut after, None, "cmux", false);
    assert_eq!(after, before);
    assert!(!before.contains_key(CLOUD_V2_PROFILE));
}

#[test]
fn on_the_bridge_is_a_built_in_harness_that_signs_in_as_the_cmux_account() {
    let mut found = BTreeMap::new();
    add_cloud_v2(&mut found, bridge(), "/App/bin/cmux", false);
    let v2 = &found[CLOUD_V2_PROFILE];
    assert_eq!(v2.kind, HarnessKind::Acp);
    assert_eq!(v2.argv, vec!["/App/bin/cmux-cloud-v2-bridge"]);
    assert_eq!(v2.family.as_deref(), Some("cloud-v2"));
    assert_eq!(
        v2.env["CMUX_CLOUD_V2_TOKEN_COMMAND"],
        r#"["/App/bin/cmux","--json","auth","token"]"#
    );
    assert_eq!(v2.env["BUN_OPTIONS"], "");
    // No token is ever written into the profile.
    assert!(!v2.env.contains_key(CLOUD_V2_TOKEN_ENV));
}

#[test]
fn a_token_given_in_the_environment_is_used_instead_of_the_account() {
    let mut found = BTreeMap::new();
    add_cloud_v2(&mut found, bridge(), "cmux", true);
    let v2 = &found[CLOUD_V2_PROFILE];
    assert!(!v2.env.contains_key("CMUX_CLOUD_V2_TOKEN_COMMAND"));
    assert!(!v2.env.contains_key(CLOUD_V2_TOKEN_ENV));
}

#[test]
fn a_cloud_v2_profile_file_still_wins() {
    let mut found = BTreeMap::new();
    add_cloud_v2(&mut found, bridge(), "cmux", false);
    let mine = HarnessProfile { argv: vec!["/mine".into()], ..found[CLOUD_V2_PROFILE].clone() };
    let mut found = BTreeMap::from([(CLOUD_V2_PROFILE.to_owned(), mine.clone())]);
    add_cloud_v2(&mut found, bridge(), "cmux", false);
    assert_eq!(found[CLOUD_V2_PROFILE], mine);
}

#[test]
fn the_bridge_is_the_one_named_then_the_one_beside_this_binary_then_path() {
    let which = |bin: &str| Some(format!("/path/{bin}"));
    let none = |_: &str| None;
    let yes = |_: &std::path::Path| true;
    let no = |_: &std::path::Path| false;
    let beside = Some(std::path::PathBuf::from("/App/bin/cmux-cloud-v2-bridge"));
    // A script runs with bun; no bun, no bridge.
    assert_eq!(
        cloud_v2_bridge(Some("/src/main.ts".into()), beside.clone(), &which, &yes),
        Some(vec!["/path/bun".into(), "/src/main.ts".into()])
    );
    assert_eq!(cloud_v2_bridge(Some("/src/main.ts".into()), beside.clone(), &none, &yes), None);
    assert_eq!(
        cloud_v2_bridge(Some("/opt/bridge".into()), beside.clone(), &none, &no),
        Some(vec!["/opt/bridge".into()])
    );
    assert_eq!(
        cloud_v2_bridge(None, beside.clone(), &which, &yes),
        Some(vec!["/App/bin/cmux-cloud-v2-bridge".into()])
    );
    assert_eq!(
        cloud_v2_bridge(None, beside.clone(), &which, &no),
        Some(vec!["/path/cmux-cloud-v2-bridge".into()])
    );
    assert_eq!(cloud_v2_bridge(None, beside, &none, &no), None);
}
