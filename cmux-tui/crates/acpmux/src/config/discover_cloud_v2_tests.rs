use super::*;

fn bridge() -> Option<Vec<String>> {
    Some(vec!["/App/bin/cmux-cloud-v2-bridge".into()])
}

#[test]
fn with_no_bridge_discovery_is_what_it_was() {
    // A computer with no bridge offers no Cloud harness; nothing else changes.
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

#[test]
fn only_the_bridge_beside_this_binary_is_the_bundled_one() {
    // A profile's own program, a script run with bun, and a bridge with arguments are not it.
    assert!(!bundled_cloud_v2(&["/mine".into()]));
    assert!(!bundled_cloud_v2(&["/usr/bin/bun".into(), "/opt/bridge.ts".into()]));
    assert!(!bundled_cloud_v2(&[]));
    let beside = self_exe().and_then(|(exe, _)| exe.parent().map(|d| d.join(CLOUD_V2_BRIDGE_BIN)));
    if let Some(beside) = beside {
        let program = beside.to_string_lossy().into_owned();
        assert!(bundled_cloud_v2(std::slice::from_ref(&program)));
        assert!(!bundled_cloud_v2(&[program, "--flag".into()]));
    }
}
