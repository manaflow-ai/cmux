use super::*;
use crate::byo_endpoint;
use crate::config::{Config, DeclaredModel};
use cmux_cloud_client::backend::Backend;

fn prod() -> Option<String> {
    Some(Backend::Production.platform().to_owned())
}

#[test]
fn signed_in_cmux_models_are_built_in_on_the_platform_the_app_runs_against() {
    let mut found = BTreeMap::new();
    add_cmux_models(&mut found, Some("/bin/claude".into()), "/App/bin/cmux", prod());
    let cmux = &found[CMUX_MODELS_PROFILE];
    assert_eq!(cmux.kind, HarnessKind::ClaudeStdio);
    // The profile Settings' cmux models add writes: Claude Code with only the helper as settings.
    let helper = byo_endpoint::cmux_models_helper("/App/bin/cmux");
    assert_eq!(
        cmux.argv,
        vec![
            "/bin/claude".to_owned(),
            "--settings".to_owned(),
            byo_endpoint::cmux_models_settings(&helper)
        ]
    );
    assert!(cmux.argv[2].contains("auth token"), "{:?}", cmux.argv);
    let base = byo_endpoint::cmux_models_base(Backend::Production.platform());
    assert!(byo_endpoint::is_cmux_models_url(&base));
    assert_eq!(cmux.env["ANTHROPIC_BASE_URL"], base);
    assert_eq!(cmux.env["ANTHROPIC_MODEL"], CMUX_MODELS_DEFAULT_MODEL);
    assert_eq!(cmux.env[byo_endpoint::CMUX_HELPER_TTL_ENV], byo_endpoint::CMUX_HELPER_TTL_MS);
    // An endpoint harness: no family or global route rewrites it, and the picker reads it as cmux.
    assert_eq!(byo_endpoint::Kind::of_env(&cmux.env), Some(byo_endpoint::Kind::Anthropic));
    assert_eq!(cmux.model.as_deref(), Some("particle-ai/particle-1"));
    assert_eq!(
        cmux.models,
        vec![
            DeclaredModel::Full {
                id: "particle-ai/particle-1".into(),
                name: Some("Particle-1 (Lil Cmux)".into()),
            },
            DeclaredModel::Full {
                id: "deepseek-ai/deepseek-v41-flash-1017".into(),
                name: Some("DeepSeek V4.1 Flash".into()),
            },
            DeclaredModel::Full {
                id: "moonshotai/kimi-k3.1-pro".into(),
                name: Some("Kimi K3.1 Pro".into()),
            },
            DeclaredModel::Full {
                id: "particle-ai/glm-5.3-flash".into(),
                name: Some("GLM 5.3 Flash".into()),
            },
        ]
    );
    // No key and no token anywhere in the profile.
    assert!(!cmux.env.contains_key(byo_endpoint::ANTHROPIC_KEY_ENV));
    assert!(!cmux.env.contains_key("ANTHROPIC_API_KEY"));
}

#[test]
fn staging_and_development_apps_get_their_own_router() {
    for backend in [Backend::Staging, Backend::Development] {
        let mut found = BTreeMap::new();
        add_cmux_models(
            &mut found,
            Some("claude".into()),
            "cmux",
            Some(backend.platform().to_owned()),
        );
        assert_eq!(
            found[CMUX_MODELS_PROFILE].env["ANTHROPIC_BASE_URL"],
            byo_endpoint::cmux_models_base(backend.platform())
        );
    }
}

#[test]
fn nothing_is_added_without_claude_or_a_known_cmux_platform() {
    let mut found = BTreeMap::new();
    add_cmux_models(&mut found, None, "cmux", prod());
    assert!(found.is_empty());
    // No platform named (an app that could not read its Cloud selection), a local stack, or any
    // other origin: no router to sign into, so nothing is offered.
    for platform in
        [None, Some("http://127.0.0.1:8787".to_owned()), Some("https://example.com".into())]
    {
        add_cmux_models(&mut found, Some("claude".into()), "cmux", platform);
        assert!(found.is_empty());
    }
}

#[test]
fn a_profile_named_cmux_still_wins() {
    let mine = HarnessProfile {
        kind: HarnessKind::Acp,
        argv: vec!["/mine".into()],
        env: BTreeMap::new(),
        description: None,
        fallback: None,
        family: None,
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut found = BTreeMap::from([(CMUX_MODELS_PROFILE.to_owned(), mine.clone())]);
    add_cmux_models(&mut found, Some("claude".into()), "cmux", prod());
    assert_eq!(found[CMUX_MODELS_PROFILE], mine);
}

#[test]
fn a_persons_own_cmux_models_endpoint_keeps_the_built_in_one_out() {
    let mut built_in = BTreeMap::new();
    add_cmux_models(&mut built_in, Some("claude".into()), "cmux", prod());
    // Settings' add: the same endpoint under its own id.
    let mut cfg = Config::default();
    cfg.harnesses.insert("cmux-models".into(), built_in[CMUX_MODELS_PROFILE].clone());
    cfg.join_discovered(built_in.clone());
    assert!(!cfg.harnesses.contains_key(CMUX_MODELS_PROFILE));
    // With none of their own, it joins as a discovered harness.
    let mut cfg = Config::default();
    cfg.join_discovered(built_in);
    assert!(cfg.harnesses.contains_key(CMUX_MODELS_PROFILE));
    assert!(cfg.discovered.contains(CMUX_MODELS_PROFILE));
}

fn origin(pairs: &[(&str, &str)]) -> Option<String> {
    cmux_models_platform_origin(|key| {
        pairs.iter().find(|(k, _)| *k == key).map(|(_, v)| (*v).to_owned())
    })
}

#[test]
fn platform_origin_falls_back_from_platform_env_to_cloud_backend_and_cloud_env() {
    // 1. Explicit CMUX_PLATFORM_ORIGIN / CMUX_PLATFORM_URL win over Cloud env vars.
    assert_eq!(
        origin(&[
            ("CMUX_PLATFORM_ORIGIN", Backend::Staging.platform()),
            ("CMUX_NEXT_CLOUD_BACKEND", Backend::Production.owner_api()),
            ("CMUX_NEXT_CLOUD_ENV", "prod"),
        ]),
        Some(Backend::Staging.platform().to_owned())
    );
    assert_eq!(
        origin(&[
            ("CMUX_PLATFORM_URL", Backend::Development.platform()),
            ("CMUX_NEXT_CLOUD_ENV", "prod"),
        ]),
        Some(Backend::Development.platform().to_owned())
    );
    // 2. CMUX_NEXT_CLOUD_BACKEND maps owner API, platform origin, or backend name.
    for backend in [Backend::Production, Backend::Staging, Backend::Development] {
        assert_eq!(
            origin(&[("CMUX_NEXT_CLOUD_BACKEND", backend.owner_api())]),
            Some(backend.platform().to_owned())
        );
        assert_eq!(
            origin(&[("CMUX_NEXT_CLOUD_BACKEND", backend.platform())]),
            Some(backend.platform().to_owned())
        );
    }
    assert_eq!(
        origin(&[("CMUX_NEXT_CLOUD_BACKEND", "staging"), ("CMUX_NEXT_CLOUD_ENV", "prod")]),
        Some(Backend::Staging.platform().to_owned())
    );
    // 3. CMUX_NEXT_CLOUD_ENV falls back when neither platform nor backend is set.
    assert_eq!(
        origin(&[("CMUX_NEXT_CLOUD_ENV", "prod")]),
        Some(Backend::Production.platform().to_owned())
    );
    assert_eq!(
        origin(&[("CMUX_NEXT_CLOUD_ENV", "staging")]),
        Some(Backend::Staging.platform().to_owned())
    );
    assert_eq!(
        origin(&[("CMUX_NEXT_CLOUD_ENV", "dev")]),
        Some(Backend::Development.platform().to_owned())
    );
    // 4. App-launched acpmux (`CMUX_BUNDLE_ID` set, no explicit cloud env) defaults to Production.
    assert_eq!(
        origin(&[("CMUX_BUNDLE_ID", "com.cmuxterm.app.nightly")]),
        Some(Backend::Production.platform().to_owned())
    );
    assert_eq!(
        origin(&[
            ("CMUX_BUNDLE_ID", "com.cmuxterm.app.nightly"),
            ("CMUX_NEXT_CLOUD_ENV", "staging"),
        ]),
        Some(Backend::Staging.platform().to_owned())
    );
    // Unknown or local origins return None and do not fall through to CMUX_NEXT_CLOUD_ENV or CMUX_BUNDLE_ID.
    assert_eq!(
        origin(&[
            ("CMUX_PLATFORM_ORIGIN", "http://127.0.0.1:8787"),
            ("CMUX_NEXT_CLOUD_ENV", "prod"),
            ("CMUX_BUNDLE_ID", "com.cmuxterm.app.nightly"),
        ]),
        None
    );
    assert_eq!(
        origin(&[
            ("CMUX_NEXT_CLOUD_BACKEND", "http://127.0.0.1:8787"),
            ("CMUX_NEXT_CLOUD_ENV", "prod"),
            ("CMUX_BUNDLE_ID", "com.cmuxterm.app.nightly"),
        ]),
        None
    );
    assert_eq!(
        origin(&[
            ("CMUX_NEXT_CLOUD_ENV", "local"),
            ("CMUX_BUNDLE_ID", "com.cmuxterm.app.nightly"),
        ]),
        None
    );
    assert_eq!(origin(&[("CMUX_BUNDLE_ID", "   ")]), None);
    assert_eq!(origin(&[]), None);
}
