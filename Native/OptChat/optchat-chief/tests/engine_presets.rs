//! `chief engine set --preset opus|hybrid|codex` (Leo, 2026-10-23: "we can
//! have vanilla all opus 5.5 med chief, we can have forced hybrid chief, and
//! we can have pure codex chief").

use optchat_chief::engine::{EngineChoice, apply_flags};

fn flags(words: &[&str]) -> optchat_chief::cli::Flags {
    optchat_chief::cli::Flags::parse(&words.iter().map(|w| (*w).to_owned()).collect::<Vec<_>>())
}

fn set(choice: EngineChoice, words: &[&str]) -> Result<EngineChoice, String> {
    let mut all = vec!["engine", "set"];
    all.extend_from_slice(words);
    apply_flags(choice, &flags(&all))
}

/// A choice with every field a preset owns set to something else, and the
/// reaction classifier set, which no preset touches.
fn busy() -> EngineChoice {
    EngineChoice {
        harness: Some("opencode".into()),
        model: Some("m".into()),
        effort: Some("max".into()),
        compactor_harness: Some("opencode".into()),
        compactor_model: Some("cm".into()),
        speed: Some("fast".into()),
        compactor_speed: Some("fast".into()),
        classifier_model: Some("classifier".into()),
        reactions_can_wake: Some(false),
        subagent_routing: Some("auto".into()),
        subagent_harness: Some("opencode".into()),
        ..EngineChoice::default()
    }
}

#[test]
fn opus_preset_is_opus_5_5_medium_everywhere() {
    let c = set(busy(), &["--preset", "opus"]).unwrap();
    assert_eq!(c.harness.as_deref(), Some("claude"));
    assert_eq!(c.model.as_deref(), Some("claude-opus-5-5"));
    assert_eq!(c.effort.as_deref(), Some("medium"));
    assert_eq!(
        c.speed, None,
        "the Claude preset leaves speed at the harness default"
    );
    // The compactor and subagents follow the Claude route.
    assert_eq!(c.compactor_harness, None);
    assert_eq!(c.compactor_model, None);
    assert_eq!(c.compactor_speed, None);
    assert_eq!(c.subagent_harness, None);
    assert_eq!(c.subagent_routing.as_deref(), Some("off"));
    // Untouched.
    assert_eq!(c.classifier_model.as_deref(), Some("classifier"));
    assert_eq!(c.reactions_can_wake, Some(false));
}

#[test]
fn hybrid_preset_forces_every_subagent_onto_codex() {
    let c = set(busy(), &["--preset", "hybrid"]).unwrap();
    assert_eq!(c.harness.as_deref(), Some("claude"));
    assert_eq!(c.model.as_deref(), Some("claude-opus-5-5"));
    assert_eq!(c.effort.as_deref(), Some("medium"));
    assert_eq!(c.subagent_harness.as_deref(), Some("codex"));
    // Forced: a spawn may not name another harness.
    assert_eq!(c.subagent_routing.as_deref(), Some("off"));
    assert_eq!(c.compactor_harness, None);
}

#[test]
fn codex_preset_is_codex_everywhere() {
    let c = set(busy(), &["--preset", "codex"]).unwrap();
    assert_eq!(c.harness.as_deref(), Some("codex"));
    assert_eq!(c.model, None, "codex's own default model");
    assert_eq!(c.effort, None);
    assert_eq!(c.speed.as_deref(), Some("fast"));
    assert_eq!(c.compactor_harness.as_deref(), Some("codex"));
    assert_eq!(c.compactor_model, None, "never a Claude model on codex");
    assert_eq!(c.compactor_speed.as_deref(), Some("fast"));
    assert_eq!(c.subagent_harness.as_deref(), Some("codex"));
    assert_eq!(c.subagent_routing.as_deref(), Some("off"));
}

#[test]
fn other_flags_adjust_a_preset_and_unknown_presets_are_refused() {
    let c = set(
        EngineChoice::default(),
        &[
            "--preset",
            "codex",
            "--model",
            "gpt-6-astra",
            "--effort",
            "high",
        ],
    )
    .unwrap();
    assert_eq!(c.harness.as_deref(), Some("codex"));
    assert_eq!(c.model.as_deref(), Some("gpt-6-astra"));
    assert_eq!(c.effort.as_deref(), Some("high"));
    let err = set(EngineChoice::default(), &["--preset", "sonnet"]).unwrap_err();
    assert!(err.contains("opus, hybrid, codex"), "{err}");
    assert!(optchat_chief::engine::USAGE.contains("--preset opus|hybrid|codex"));
}

#[test]
fn summary_settings_explain_when_a_change_applies() {
    let home = tempfile::tempdir().unwrap();
    let result = optchat_chief::engine::run(&flags(&[
        "engine",
        "set",
        "--mux-home",
        home.path().to_str().unwrap(),
        "--compactor-harness",
        "codex",
        "--compactor-speed",
        "fast",
    ]))
    .unwrap();
    assert!(result.contains("next summary"), "{result}");
    let saved = optchat_chief::engine::load(&optchat_chief::engine::path(home.path()));
    assert_eq!(saved.compactor_speed.as_deref(), Some("fast"));
    assert_eq!(saved.harness, None);
    assert_eq!(saved.speed, None);
}

#[test]
fn changing_harness_resets_only_the_previous_turn_options() {
    let mut prior = busy();
    prior.compactor_model = Some("direct:morph-ultra/morph-dsv41flash".into());
    prior.compactor_harness = Some("pi".into());
    let unchanged = set(prior.clone(), &["--harness", "opencode"]).unwrap();
    assert_eq!(unchanged.model, prior.model);
    assert_eq!(unchanged.speed, prior.speed);
    assert_eq!(unchanged.effort, prior.effort);

    let changed = set(prior.clone(), &["--harness", " claude "]).unwrap();
    assert_eq!(changed.harness.as_deref(), Some("claude"));
    assert_eq!(changed.model, None);
    assert_eq!(changed.speed, None);
    assert_eq!(changed.effort, None);
    assert_eq!(changed.compactor_harness, prior.compactor_harness);
    assert_eq!(changed.compactor_model, prior.compactor_model);
    assert_eq!(changed.compactor_speed, prior.compactor_speed);
    assert_eq!(changed.classifier_model, prior.classifier_model);

    let explicit = set(
        prior.clone(),
        &[
            "--harness",
            "codex",
            "--model",
            "gpt-6.3-astra",
            "--effort",
            "medium",
            "--speed",
            "fast",
        ],
    )
    .unwrap();
    assert_eq!(explicit.model.as_deref(), Some("gpt-6.3-astra"));
    assert_eq!(explicit.effort.as_deref(), Some("medium"));
    assert_eq!(explicit.speed.as_deref(), Some("fast"));
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().to_str().unwrap();
    optchat_chief::engine::save_resolved(
        dir.path(),
        &optchat_chief::engine::ResolvedEngine {
            turn: Some(optchat_chief::engine::ResolvedHarness {
                harness: "claude".into(),
                ..Default::default()
            }),
            ..Default::default()
        },
    )
    .unwrap();
    let reset = set(prior, &["--mux-home", home, "--harness", "default"]).unwrap();
    assert_eq!(reset.harness, None);
    assert_eq!(reset.model, None);
    assert_eq!(reset.speed, None);
    assert_eq!(reset.effort, None);
}

#[test]
fn reselecting_the_host_default_harness_preserves_explicit_options() {
    use optchat_chief::engine::{ResolvedEngine, ResolvedHarness, save_resolved};
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().to_str().unwrap();
    for harness in ["claude", "codex-app-server"] {
        let resolved = ResolvedEngine {
            turn: Some(ResolvedHarness {
                harness: harness.into(),
                ..Default::default()
            }),
            ..Default::default()
        };
        save_resolved(dir.path(), &resolved).unwrap();
        let implicit = set(
            EngineChoice::default(),
            &["--model", "picked", "--effort", "high", "--speed", "fast"],
        )
        .unwrap();
        let named = set(
            implicit.clone(),
            &["--mux-home", home, "--harness", harness],
        )
        .unwrap();
        assert_eq!(named.harness.as_deref(), Some(harness));
        assert_eq!(named.model, implicit.model);
        assert_eq!(named.effort, implicit.effort);
        assert_eq!(named.speed, implicit.speed);
        let back = set(named, &["--mux-home", home, "--harness", "default"]).unwrap();
        assert_eq!(back, implicit);
        let other = set(implicit, &["--mux-home", home, "--harness", "antigravity"]).unwrap();
        assert_eq!(other.model, None);
        assert_eq!(other.effort, None);
        assert_eq!(other.speed, None);
    }
}

#[test]
fn a_host_alias_is_the_turn_default_even_when_it_resolves_to_a_different_profile() {
    let dir = tempfile::tempdir().unwrap();
    let file = optchat_chief::engine::resolved_path(dir.path());
    std::fs::create_dir_all(file.parent().unwrap()).unwrap();
    std::fs::write(
        file,
        serde_json::json!({
            "turn_route": "claude-sr",
            "turn": {"harness":"claude","kind":"claude-stdio","argv0":"claude"}
        })
        .to_string(),
    )
    .unwrap();
    let home = dir.path().to_str().unwrap();
    let prior = set(EngineChoice::default(), &["--model", "selected"]).unwrap();
    let apply = |h| set(prior.clone(), &["--mux-home", home, "--harness", h]).unwrap();
    assert_eq!(apply("claude-sr").model, prior.model);
    assert_eq!(apply("claude").model, None);
}
