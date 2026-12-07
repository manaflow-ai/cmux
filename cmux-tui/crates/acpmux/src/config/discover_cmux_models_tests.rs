use super::*;

fn cli() -> Option<std::path::PathBuf> {
    Some("/App/bin/cmux".into())
}

fn with_claude() -> BTreeMap<String, HarnessProfile> {
    let only_claude = |bin: &str| (bin == "claude").then(|| "/usr/local/bin/claude".to_owned());
    discover_harnesses_from(None, &only_claude)
}

// cmux#76316: the picker's cmux tab said "Cmux not installed" on a Mac with Claude Code and the
// app: no profile of family `cmux` was ever there unless the person added cmux models by hand.
#[test]
fn claude_code_and_the_app_cli_offer_the_cmux_models_harness() {
    let mut found = with_claude();
    add_cmux_models(&mut found, cli(), None);
    let cmux = &found[CMUX_MODELS_PROFILE];
    assert_eq!(cmux.kind, HarnessKind::ClaudeStdio);
    assert_eq!(cmux.family.as_deref(), Some("cmux"));
    // The catalog's `cmux` entry joins it by family (webviews modelCatalogData.ts familyOf).
    assert_eq!(super::super::derive_family(CMUX_MODELS_PROFILE, cmux), "cmux");
    assert_eq!(
        cmux.argv,
        vec![
            "/usr/local/bin/claude".to_owned(),
            "--settings".to_owned(),
            r#"{"apiKeyHelper":"'/App/bin/cmux' auth token"}"#.to_owned(),
        ]
    );
    let platform = cmux_cloud_client::backend::Backend::Production.platform();
    assert_eq!(cmux.env["ANTHROPIC_BASE_URL"], format!("{platform}/v1/inference"));
    assert!(crate::byo_endpoint::is_cmux_models_url(&cmux.env["ANTHROPIC_BASE_URL"]));
    // Every Claude Code slot runs the picked model: the router serves no Claude model.
    for slot in [
        "ANTHROPIC_MODEL",
        "ANTHROPIC_DEFAULT_OPUS_MODEL",
        "ANTHROPIC_DEFAULT_SONNET_MODEL",
        "ANTHROPIC_DEFAULT_HAIKU_MODEL",
        "ANTHROPIC_SMALL_FAST_MODEL",
    ] {
        assert_eq!(cmux.env[slot], "${model}", "{slot}");
    }
    // An own endpoint: the spawn clears the person's inherited ANTHROPIC_* and no key is stored.
    assert_eq!(
        crate::byo_endpoint::Kind::of_env(&cmux.env),
        Some(crate::byo_endpoint::Kind::Anthropic)
    );
    assert!(!cmux.env.contains_key(crate::byo_endpoint::ANTHROPIC_KEY_ENV));
    assert_eq!(
        cmux.env[crate::byo_endpoint::CMUX_HELPER_TTL_ENV],
        crate::byo_endpoint::CMUX_HELPER_TTL_MS
    );
}

#[test]
fn the_named_platform_is_the_router_a_dev_build_uses() {
    let mut found = with_claude();
    let staging = cmux_cloud_client::backend::Backend::Staging.platform();
    add_cmux_models(&mut found, cli(), Some(staging));
    assert_eq!(
        found[CMUX_MODELS_PROFILE].env["ANTHROPIC_BASE_URL"],
        format!("{staging}/v1/inference")
    );
}

#[test]
fn no_claude_code_or_no_app_cli_offers_nothing() {
    let mut none = discover_harnesses_from(None, &|_| None);
    let before = none.clone();
    add_cmux_models(&mut none, cli(), None);
    assert_eq!(none, before);

    let mut found = with_claude();
    let before = found.clone();
    add_cmux_models(&mut found, None, None);
    assert_eq!(found, before);
}

#[test]
fn a_profile_named_cmux_wins() {
    let mut found = with_claude();
    let own = HarnessProfile {
        kind: HarnessKind::Acp,
        argv: vec!["/opt/mine".into()],
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    found.insert(CMUX_MODELS_PROFILE.into(), own.clone());
    add_cmux_models(&mut found, cli(), None);
    assert_eq!(found[CMUX_MODELS_PROFILE], own);
}
