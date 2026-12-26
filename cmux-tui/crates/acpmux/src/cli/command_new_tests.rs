use super::*;
use clap::Parser;

#[test]
fn a_lone_prompt_with_spaces_stays_the_prompt() {
    let mut args = New::try_parse_from(["new", "fix the bug"]).unwrap().args;
    let notices = args.apply_compat();
    assert_eq!(args.prompt, ["fix the bug"]);
    assert!(args.name.is_none());
    assert!(notices.is_empty());
}

#[test]
fn a_detached_lone_name_is_the_name_not_the_prompt() {
    // `acpmux new codex-nightly-check -m codex -d` named the session "codex" and sent
    // the name as its first prompt (Leo, 2026-11-21: "under the name \"codex\" instead of
    // the one I gave it"). Placed or local, the word is the name.
    for argv in [
        &["new", "codex-nightly-check", "-m", "codex", "-d"][..],
        &["new", "-d", "codex-nightly-check", "--machine", "auto"][..],
        &["new", "--detach", "codex-nightly-check", "--machine", "far-host"][..],
    ] {
        let mut args = New::try_parse_from(argv).unwrap().args;
        let notices = args.apply_compat();
        assert_eq!(args.name.as_deref(), Some("codex-nightly-check"), "{argv:?}");
        assert!(args.prompt.is_empty(), "{argv:?}");
        assert!(args.detach, "{argv:?}");
        assert_eq!(notices.len(), 1, "{argv:?}");
    }
    // With -n given, the lone word is the prompt, as asked.
    let mut args = New::try_parse_from(["new", "-n", "probe", "-d", "continue"]).unwrap().args;
    args.apply_compat();
    assert_eq!(args.name.as_deref(), Some("probe"));
    assert_eq!(args.prompt, ["continue"]);
}

#[derive(Parser)]
struct New {
    #[command(flatten)]
    args: NewArgs,
}

#[test]
fn inference_mode_reaches_session_new_and_preserves_the_model_id() -> Result<(), String> {
    for mode in ["free", "free_zdr", "zdr"] {
        for (harness, model) in [
            ("cmux", "particle-ai/particle-1"),
            ("cmux-models", "moonshotai/kimi-k3.1-pro"),
            ("cloud-v2", "claude/particle-ai/particle-1"),
        ] {
            let spec = format!("{harness}/{model}");
            let args = New::try_parse_from(["new", "-m", &spec, "--inference-mode", mode])
                .map_err(|error| error.to_string())?
                .args;
            let meta = args.target_meta().map_err(|error| error.message())?;
            assert_eq!(meta, json!({"harness": harness, "model": model, "inferenceMode": mode}));
            let mut env = Default::default();
            crate::session_env::inference::record(&mut env, Some(harness), Some(&meta))
                .map_err(|error| error.message)?;
            assert_eq!(crate::session_env::inference::stored(&env), Some(mode));
        }
    }
    Ok(())
}

#[test]
fn inference_mode_prevents_reusing_a_different_or_unknown_route() -> Result<(), String> {
    let args = New::try_parse_from([
        "new",
        "-m",
        "cmux/particle-ai/particle-1",
        "--inference-mode",
        "free_zdr",
        "--name",
        "chat",
        "--reuse",
    ])
    .map_err(|error| error.to_string())?
    .args;
    args
        .check_inference_reuse(&json!({"harness": "cmux", "inferenceMode": "free_zdr"}))
        .map_err(|error| error.message())?;
    for info in [
        json!({"harness": "cmux", "inferenceMode": "free"}),
        json!({"harness": "cmux", "inferenceMode": "zdr"}),
        json!({"harness": "cmux"}),
        json!({"harness": "codex", "inferenceMode": "free_zdr"}),
    ] {
        assert!(args.check_inference_reuse(&info).is_err());
    }
    for (locale, unsupported, reused) in [
        (
            "C",
            super::InferenceValidationError::UNSUPPORTED_HARNESS_EN,
            super::InferenceValidationError::REUSED_ROUTE_MISMATCH_EN,
        ),
        (
            "ja_JP.UTF-8",
            super::InferenceValidationError::UNSUPPORTED_HARNESS_JA,
            super::InferenceValidationError::REUSED_ROUTE_MISMATCH_JA,
        ),
    ] {
        let env = [("LC_ALL".to_owned(), locale.to_owned())].into_iter().collect();
        crate::tool_env::sync_scope(env, || {
            let unsupported_args = New::try_parse_from([
                "new",
                "-m",
                "codex",
                "--inference-mode",
                "free_zdr",
            ])
            .expect("unsupported harness arguments should parse")
            .args;
            let unsupported_error = unsupported_args.target_meta().unwrap_err();
            assert_eq!(unsupported_error.message(), unsupported);
            let reused_error = args
                .check_inference_reuse(&json!({"harness": "cmux", "inferenceMode": "zdr"}))
                .unwrap_err();
            assert_eq!(reused_error.message(), reused);
        });
    }
    Ok(())
}

#[test]
fn inference_mode_never_defaults_or_goes_to_an_unrelated_harness() -> Result<(), String> {
    for spec in ["cmux", "claude", "cloud-v2"] {
        let args = New::try_parse_from(["new", "-m", spec]).map_err(|e| e.to_string())?.args;
        assert_eq!(
            args.target_meta().map_err(|error| error.message())?,
            json!({"harness": spec})
        );
    }
    let args = New::try_parse_from(["new", "-m", "codex", "--inference-mode", "free"])
        .map_err(|e| e.to_string())?
        .args;
    assert_eq!(
        args.target_meta().unwrap_err(),
        super::InferenceValidationError::UnsupportedHarness
    );
    for flags in [
        &["new", "-m", "cmux", "--inference-mode", "paid"][..],
        &["new", "-m", "cmux", "--inference-mode", "free-zdr"],
        &["new", "-m", "cmux", "--inference-mode", "free", "--inference-mode", "zdr"],
        &["new", "-m", "cmux", "--inference-mode", "zdr", "--parent", "lead"],
        &["new", "--inference-mode", "free"],
    ] {
        assert!(New::try_parse_from(flags).is_err(), "{flags:?}");
    }
    Ok(())
}

#[test]
fn an_explicit_inference_mode_requires_a_daemon_that_advertises_it() {
    let failure = super::require_inference_feature(true, false).unwrap_err();
    for (locale, recovery) in [
        ("C", "Restart cmux and run this command again."),
        ("ja_JP.UTF-8", "cmux を再起動して、このコマンドをもう一度実行してください。"),
    ] {
        let env = [("LC_ALL".to_owned(), locale.to_owned())].into_iter().collect();
        let message = crate::tool_env::sync_scope(env, || failure.message());
        assert!(message.contains("--inference-mode") && message.contains(recovery), "{message}");
    }
    assert!(super::require_inference_feature(true, true).is_ok());
    assert!(super::require_inference_feature(false, false).is_ok());
}

#[test]
fn compatibility_spellings_keep_the_name_and_wait_on_local() {
    let mut args = New::try_parse_from([
        "new",
        "codex-nightly-check",
        "--harness",
        "codex",
        "--stay",
        "--wait",
    ])
    .unwrap()
    .args;
    let notices = args.apply_compat();
    assert_eq!(args.name.as_deref(), Some("codex-nightly-check"));
    assert!(args.prompt.is_empty());
    assert_eq!(args.host.as_deref(), Some("local"));
    assert!(args.detach);
    assert_eq!(notices.len(), 3);
}

#[test]
fn wait_with_an_explicit_name_keeps_the_name_without_a_prompt() {
    let mut args =
        New::try_parse_from(["new", "--name", "codex-nightly-check", "--stay", "--wait"])
            .unwrap()
            .args;
    let notices = args.apply_compat();
    assert_eq!(args.name.as_deref(), Some("codex-nightly-check"));
    assert!(args.prompt.is_empty());
    assert_eq!(args.host.as_deref(), Some("local"));
    assert!(args.detach);
    assert_eq!(notices.len(), 2);
}

#[test]
fn prompt_aliases_keep_their_single_positional_prompt() {
    for mut args in [
        New::try_parse_from(["new", "do the work", "--detach"]).unwrap().args,
        New::try_parse_from(["new", "do the work", "--quiet"]).unwrap().args,
    ] {
        args.apply_compat();
        assert_eq!(args.prompt, ["do the work"]);
        assert!(args.name.is_none());
    }
}

#[test]
fn wait_with_a_prompt_uses_an_explicit_name_to_disambiguate() {
    let mut args =
        New::try_parse_from(["new", "--name", "codex-nightly-check", "--wait", "do the work"])
            .unwrap()
            .args;
    args.apply_compat();
    assert_eq!(args.name.as_deref(), Some("codex-nightly-check"));
    assert_eq!(args.prompt, ["do the work"]);
    assert!(args.quiet);
    assert!(!args.detach);
}

#[test]
fn wait_without_a_prompt_creates_without_opening_the_tui() {
    let mut args = New::try_parse_from(["new", "--wait"]).unwrap().args;
    let notices = args.apply_compat();
    assert!(args.detach);
    assert!(!args.quiet);
    assert_eq!(notices.len(), 1);
}
