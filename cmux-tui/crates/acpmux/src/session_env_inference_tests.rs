use super::*;
use crate::config::add_cmux_models;
use cmux_cloud_client::backend::Backend;
use serde_json::json;

fn profile() -> HarnessProfile {
    let mut found = BTreeMap::new();
    add_cmux_models(
        &mut found,
        Some("/bin/claude".into()),
        "/App/bin/cmux",
        Some(Backend::Production.platform().to_owned()),
    );
    found.remove(CMUX_MODELS_PROFILE).unwrap()
}

#[test]
fn local_route_survives_a_restart_and_reaches_every_claude_launch() {
    for mode in ["free", "free_zdr", "zdr"] {
        let mut env = Env::new();
        record(&mut env, Some("cmux"), Some(&json!({"inferenceMode": mode}))).unwrap();
        assert!(!crate::session_env::pool_shape_ok(&env));
        let saved = serde_json::to_string(&env).unwrap();
        let restored: Env = serde_json::from_str(&saved).unwrap();
        let mut profile = profile();
        let original = profile.env["ANTHROPIC_BASE_URL"].clone();
        profile.env.insert("ANTHROPIC_BASE_URL".into(), format!("{original}/"));
        for key in ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", HEADERS]
        {
            profile.env.insert(key.into(), "unrelated-account".into());
        }
        apply(&restored, "cmux", &mut profile).unwrap();
        let settings: Value = serde_json::from_str(&profile.argv[2]).unwrap();
        assert_eq!(settings["apiKeyHelper"], "'/App/bin/cmux' auth token --inference");
        assert_eq!(settings["env"][HEADERS], format!("x-cmux-inference-mode: {mode}"));
        assert_eq!(profile.env["ANTHROPIC_BASE_URL"], format!("{original}/pinned"));
        assert_eq!(settings["env"]["ANTHROPIC_BASE_URL"], profile.env["ANTHROPIC_BASE_URL"]);
        for key in ["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN"] {
            assert_eq!(settings["env"][key], "");
            assert!(!profile.env.contains_key(key));
        }
        let model = "particle-ai/particle-1";
        for resume in [None, Some("previous")] {
            let plan = crate::claude_stdio::spawn_plan(
                &profile,
                resume,
                false,
                None,
                None,
                "default",
                Some(model),
            );
            assert!(plan.args.windows(2).any(|pair| pair == ["--model", model]));
            let cmd = crate::agent::harness_command(
                "cmux",
                &profile,
                &std::env::temp_dir(),
                Some((plan.program, plan.args)),
                None,
            )
            .unwrap();
            assert!(
                cmd.as_std().get_args().any(|arg| {
                    arg.to_str().is_some_and(|s| s.contains("auth token --inference"))
                })
            );
            let vars: BTreeMap<_, _> = cmd.as_std().get_envs().collect();
            let header = std::ffi::OsStr::new("ANTHROPIC_CUSTOM_HEADERS");
            let expected = format!("x-cmux-inference-mode: {mode}");
            assert_eq!(vars[header].and_then(|v| v.to_str()), Some(expected.as_str()));
            let base = std::ffi::OsStr::new("ANTHROPIC_BASE_URL");
            assert_eq!(
                vars[base].and_then(|v| v.to_str()),
                Some(profile.env["ANTHROPIC_BASE_URL"].as_str())
            );
            assert!(!vars.contains_key(std::ffi::OsStr::new(KEY)));
        }
    }
}

#[test]
fn every_local_fork_repins_the_original_platform_only_at_launch() {
    for backend in [Backend::Development, Backend::Staging, Backend::Production] {
        let mut found = BTreeMap::new();
        add_cmux_models(
            &mut found,
            Some("/bin/claude".into()),
            "/App/bin/cmux",
            Some(backend.platform().into()),
        );
        let original = &found[CMUX_MODELS_PROFILE];
        let url = crate::byo_endpoint::cmux_models_base(backend.platform());
        for mode in ["free", "free_zdr", "zdr"] {
            let env = for_harness(mode, CLOUD_V2_PROFILE);
            let mut child = Env::new();
            fork(&env, CMUX_MODELS_PROFILE, &mut child).unwrap();
            let mut launch = original.clone();
            apply(&child, CMUX_MODELS_PROFILE, &mut launch).unwrap();
            let settings: Value = serde_json::from_str(&launch.argv[2]).unwrap();
            assert_eq!(settings["env"]["ANTHROPIC_BASE_URL"], format!("{url}/pinned"));
            assert_eq!(launch.env["ANTHROPIC_BASE_URL"], format!("{url}/pinned"));
            assert_eq!(launch.env[HEADERS], format!("x-cmux-inference-mode: {mode}"));
            assert_eq!(original.env["ANTHROPIC_BASE_URL"], url);
        }
    }
}

#[test]
fn a_reroute_or_untrusted_profile_cannot_take_a_cmux_mode() {
    let mut env = Env::new();
    let mut p = profile();
    for harness in [CMUX_MODELS_PROFILE, "cmux-models"] {
        let error = apply(&env, harness, &mut p).unwrap_err();
        assert!(error.message.contains("--inference-mode"));
        let mut custom = profile();
        custom.env.insert("ANTHROPIC_BASE_URL".into(), "https://example.org/v1/inference".into());
        apply(&env, harness, &mut custom).unwrap();
    }
    record(&mut env, Some("cmux-models"), Some(&json!({"inferenceMode": "free"}))).unwrap();
    apply(&env, "cmux-models", &mut p).unwrap();
    // Only a canonical discovery URL may be upgraded. A profile cannot preselect our path.
    assert!(local_router("cmux-models", &p).is_none());
    assert!(apply(&env, "cmux-models", &mut p).is_err());
    assert!(apply(&env, "claude", &mut p).is_err());
    p.env.insert("ANTHROPIC_BASE_URL".into(), "https://example.org/v1/inference".into());
    assert!(apply(&env, "cmux", &mut p).is_err());
    let mut cloud = profile();
    apply(&env, CLOUD_V2_PROFILE, &mut cloud).unwrap();
    assert!(!cloud.env.contains_key("ANTHROPIC_CUSTOM_HEADERS"));
}

#[test]
fn inference_mode_is_typed_and_not_an_env_escape_hatch() {
    assert_eq!(requested(None).unwrap(), None);
    for value in [json!(null), json!(false), json!("paid"), json!("free\nx-extra: injected")] {
        assert!(requested(Some(&json!({"inferenceMode": value}))).is_err());
    }
    let mut env = Env::new();
    let meta = json!({"inferenceMode": "free_zdr"});
    assert!(record(&mut env, Some("claude"), Some(&meta)).is_err());
    assert!(crate::session_env::parse(Some(&json!({"env": {(KEY): "free"}}))).is_err());
    record(&mut env, Some(CLOUD_V2_PROFILE), Some(&meta)).unwrap();
    env.insert("OPTCHAT_TURN_SEAL".into(), "secret".into());
    let child = inherited(&env, CLOUD_V2_PROFILE);
    assert_eq!(child, Env::from([(KEY.into(), "free_zdr".into())]));
    assert_eq!(inherited(&env, "claude"), Env::from([(HISTORY.into(), "free_zdr".into())]));
}

#[test]
fn a_saved_cmux_helper_upgrades_only_its_original_command() {
    let helper = cmux_models_helper("/A user's app/bin/cmux");
    let old = helper.strip_suffix(" --inference").unwrap();
    assert_eq!(inference_helper(old).as_deref(), Some(helper.as_str()));
    assert_eq!(inference_helper(&helper).as_deref(), Some(helper.as_str()));
    assert!(inference_helper("'other' auth token").is_none());
    assert!(inference_helper("'cmux' auth token; echo 'cmux' auth token").is_none());
    let mut profile = profile();
    profile.argv[2] = json!({"apiKeyHelper": old, "outputStyle": "brief"}).to_string();
    let env = Env::from([(KEY.into(), "free_zdr".into())]);
    apply(&env, "cmux-models", &mut profile).unwrap();
    let settings: Value = serde_json::from_str(&profile.argv[2]).unwrap();
    assert_eq!(settings["apiKeyHelper"], helper);
    assert_eq!(settings["outputStyle"], "brief");
}

#[test]
fn a_guarded_move_revalidates_the_mode_and_discards_all_other_env() {
    let mut env = Env::from([
        (KEY.into(), "zdr".into()),
        ("ANTHROPIC_AUTH_TOKEN".into(), "untrusted".into()),
        ("CMUX_WORKSPACE_ID".into(), "untrusted".into()),
    ]);
    assert_eq!(for_transfer(&env, "cmux").unwrap(), Env::from([(KEY.into(), "zdr".into())]));
    assert!(for_transfer(&env, "claude").is_err());
    env.insert(KEY.into(), "free\nother: header".into());
    assert!(for_transfer(&env, "cmux").is_err());
}

#[test]
fn protected_history_cannot_be_switched_to_sharing_even_through_another_provider() {
    for mode in ["free_zdr", "zdr"] {
        let parent = Env::from([(KEY.into(), mode.into())]);
        let mut other = Env::new();
        fork(&parent, "claude", &mut other).unwrap();
        assert!(!other.contains_key(KEY));
        assert_eq!(stored(&other), Some(mode));
        let moved = for_transfer(&other, "claude").unwrap();
        for prior in [&parent, &moved] {
            for harness in ["cmux", "cmux-models", CLOUD_V2_PROFILE] {
                let mut forked = Env::new();
                fork(prior, harness, &mut forked).unwrap();
                assert_eq!(forked, parent);
                let mut requested = Env::from([(KEY.into(), "free".into())]);
                assert!(fork(prior, harness, &mut requested).is_err());
                assert!(fork(&Env::new(), harness, &mut requested).is_err());
            }
        }
    }
}

#[test]
fn inference_mode_allows_shared_forks_only_from_shared_history() {
    for harness in ["cmux", "cmux-models", CLOUD_V2_PROFILE] {
        let shared = Env::from([(KEY.into(), "free".into())]);
        let mut child = shared.clone();
        fork(&shared, harness, &mut child).unwrap();
        assert_eq!(child, shared);
        for mode in ["free_zdr", "zdr"] {
            let mut private = Env::from([(KEY.into(), mode.into())]);
            fork(&Env::new(), harness, &mut private).unwrap();
            assert_eq!(stored(&private), Some(mode));
        }
    }
}
