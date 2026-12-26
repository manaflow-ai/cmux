//! `is_particle`: which harness profiles run Particle's inference (cmux issue
//! https://github.com/manaflow-ai/cmux/issues/82812).

use std::collections::BTreeMap;

use super::*;
use crate::byo_endpoint::OWN_ENDPOINT_KEY;
use crate::config::{DeclaredModel, HarnessKind, HarnessProfile};

fn profile(env: &[(&str, &str)], models: &[&str]) -> HarnessProfile {
    HarnessProfile {
        kind: HarnessKind::Acp,
        argv: vec!["opencode".into(), "acp".into()],
        env: env
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned()))
            .collect::<BTreeMap<_, _>>(),
        description: None,
        fallback: None,
        family: None,
        models: models.iter().map(|m| DeclaredModel::Id((*m).to_owned())).collect(),
        model: None,
        effort: None,
        policy: None,
    }
}

fn opencode_at(base_url: &str, model: &str) -> HarnessProfile {
    let config = serde_json::json!({
        "model": format!("byo/{model}"),
        "provider": {"byo": {"npm": "@ai-sdk/openai-compatible", "options": {"baseURL": base_url}}},
    });
    profile(
        &[(OWN_ENDPOINT_KEY, "openai"), ("OPENCODE_CONFIG_CONTENT", &config.to_string())],
        &[&format!("byo/{model}")],
    )
}

#[test]
fn the_reported_particle_endpoint_is_particle() {
    // ~/.config/cmux-next/harnesses/particle.toml as the person had it: id `particle`, named
    // Particle-1, OpenCode at Particle's own API.
    let reported = opencode_at("https://api.particle.ai/v1", "particle-1");
    assert!(is_particle("particle", &reported));
}

#[test]
fn a_particle_endpoint_under_any_name_is_particle() {
    // Renamed, with a model id that does not say Particle: the base URL still does.
    assert!(is_particle("my-endpoint", &opencode_at("https://api.particle.ai/v1", "fast")));
    assert!(is_particle("my-endpoint", &opencode_at("https://PARTICLE.AI/v1", "fast")));
    let claude = profile(
        &[(OWN_ENDPOINT_KEY, "anthropic"), ("ANTHROPIC_BASE_URL", "https://eu.api.particle.ai")],
        &["fast"],
    );
    assert!(is_particle("work", &claude));
}

#[test]
fn particle_models_and_names_are_particle() {
    assert!(is_particle("x", &profile(&[], &["particle-ai/particle-1"])));
    assert!(is_particle("x", &opencode_at("https://llm.example.com/v1", "particle-1")));
    assert!(is_particle("particle-2", &profile(&[], &[])));
    let mut family = profile(&[], &[]);
    family.family = Some("particle".into());
    assert!(is_particle("x", &family));
}

#[test]
fn other_endpoints_and_harnesses_are_not_particle() {
    assert!(!is_particle("local", &opencode_at("http://127.0.0.1:11434/v1", "qwen3")));
    // A host that only ends in the same letters is someone else's.
    assert!(!is_particle("x", &opencode_at("https://notparticle.ai/v1", "m")));
    assert!(!is_particle("x", &opencode_at("https://particle.ai.example.com/v1", "m")));
    assert!(!is_particle("particles", &profile(&[], &["claude-opus-5-5"])));
    assert!(!is_particle("claude", &profile(&[], &[])));
}

#[test]
fn a_model_is_particles_by_its_provider_and_not_by_a_name_like_it() {
    for model in [
        "particle-1",
        "byo/particle-1",
        "particle-ai/particle-1",
        "claude/particle-ai/particle-1",
        "openrouter/Particle-AI/next",
    ] {
        assert!(is_particle_model(model), "{model}");
    }
    for model in ["acme/particle-physics", "particles", "claude-opus-5-5", "x/not-particle-ai", ""]
    {
        assert!(!is_particle_model(model), "{model}");
    }
}
