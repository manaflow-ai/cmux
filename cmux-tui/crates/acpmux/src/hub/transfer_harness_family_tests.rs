//! A chat on a custom harness profile (`claude-router`: Claude Code through a router;
//! `codex-work`) moves to a machine that has only the base agent's profile, on any target: it
//! lands on that machine's profile for the same agent instead of refusing the move (Leo
//! 2026-12-03: "Move to Cloud" refused `transfer.harness: agent "claude-router" is not configured
//! here`).
use super::received_harness;
use crate::config::{Config, base_agent};
use serde_json::json;

/// A target like a fresh Cloud machine: the stock profiles, no custom ones.
fn target() -> Config {
    serde_json::from_value(json!({"harnesses": {
        "claude": {"argv": ["claude-agent-acp"]},
        "codex": {"argv": ["codex-acp"]},
        "fake": {"argv": ["python3", "fake_agent.py"]},
    }}))
    .unwrap()
}

/// The source's profiles, as a Mac might have them: `claude-router` declares its own family.
fn source() -> Config {
    serde_json::from_value(json!({"harnesses": {
        "claude-router": {"family": "claude-router", "kind": "claude-stdio",
                       "argv": ["/usr/local/bin/claude-router"]},
        "codex-work": {"family": "codex-work", "argv": ["codex-acp"]},
        "fake-router": {"argv": ["python3", "fake_agent.py"]},
    }}))
    .unwrap()
}

/// What the source's `transfer_begin` says of `name` (`transfer_out.rs`).
fn said(name: &str) -> (String, String) {
    let cfg = source();
    (cfg.family(name).unwrap(), base_agent(name, &cfg.harnesses[name]))
}

#[test]
fn a_custom_profile_lands_on_the_targets_profile_for_the_same_agent() {
    let cfg = target();
    for (source, lands) in
        [("claude-router", "claude"), ("codex-work", "codex"), ("fake-router", "fake")]
    {
        let (family, agent) = said(source);
        let got = received_harness(&cfg, source, None, Some(&family), Some(&agent))
            .unwrap_or_else(|e| panic!("{source} must move, not: {}", e.message));
        assert_eq!(got.as_deref(), Some(lands), "{source} ({family}, {agent})");
    }
    // A source that says only its family (an older acpmux): the family, else the name's first
    // word.
    let got = received_harness(&cfg, "claude-router", None, Some("claude-router"), None).unwrap();
    assert_eq!(got.as_deref(), Some("claude"));
    // A dry run's manifest says neither.
    let got = received_harness(&cfg, "codex-work", None, None, None).unwrap();
    assert_eq!(got.as_deref(), Some("codex"));
}

#[test]
fn a_profile_of_the_same_name_still_lands_on_itself() {
    let cfg = target();
    assert_eq!(
        received_harness(&cfg, "claude", None, Some("claude"), Some("claude")).unwrap(),
        None
    );
}

#[test]
fn an_agent_nothing_here_runs_is_still_refused_and_says_what_to_do() {
    let cfg = target();
    let e = received_harness(&cfg, "antigravity-x", None, Some("antigravity"), Some("antigravity"))
        .unwrap_err();
    assert!(e.message.starts_with("transfer.harness: agent \"antigravity-x\""), "{}", e.message);
    assert!(e.message.contains("needs a harness profile named \"antigravity-x\""), "{}", e.message);
}

#[test]
fn as_still_names_the_landing_and_checks_the_agent() {
    let cfg = target();
    let got =
        received_harness(&cfg, "claude-router", Some("claude"), Some("claude"), Some("claude"))
            .unwrap();
    assert_eq!(got.as_deref(), Some("claude"));
    let e = received_harness(&cfg, "claude-router", Some("codex"), Some("claude"), Some("claude"))
        .unwrap_err();
    assert!(
        e.message.contains("a chat moves only onto a harness for the same agent"),
        "{}",
        e.message
    );
}

#[test]
fn the_base_agent_is_the_program_not_the_declared_family() {
    let cfg = source();
    assert_eq!(base_agent("claude-router", &cfg.harnesses["claude-router"]), "claude");
    assert_eq!(base_agent("codex-work", &cfg.harnesses["codex-work"]), "codex");
    assert_eq!(base_agent("fake-router", &cfg.harnesses["fake-router"]), "fake");
}

#[test]
fn as_the_base_profile_takes_a_custom_family() {
    let cfg = target();
    let (family, agent) = said("claude-router");
    let got = received_harness(&cfg, "claude-router", Some("claude"), Some(&family), Some(&agent))
        .unwrap();
    assert_eq!(got.as_deref(), Some("claude"));
}

#[test]
fn numbered_antigravity_profiles_move_to_the_default_only_when_requested() {
    let target: Config = serde_json::from_value(json!({"harnesses": {
        "antigravity": {"argv": ["/usr/local/bin/agy", "acp"]},
        "claude": {"argv": ["claude-agent-acp"]},
        "codex": {"argv": ["codex-acp"]},
    }}))
    .unwrap();
    let source: Config = serde_json::from_value(json!({"harnesses": {
        "antigravity-6": {"family": "antigravity-6", "argv": ["/opt/bin/agy", "acp"]},
        "antigravity-7": {"family": "antigravity-7", "argv": ["/opt/bin/custom-wrapper", "acp"]},
    }}))
    .unwrap();

    assert!(received_harness(&source, "antigravity", None, None, None).is_err());
    for name in ["antigravity-6", "antigravity-7"] {
        let family = source.family(name).unwrap();
        let agent = base_agent(name, &source.harnesses[name]);
        assert_eq!(agent, "antigravity", "{name} base_agent");
        let error = received_harness(&target, name, None, Some(&family), Some(&agent)).unwrap_err();
        assert!(error.message.contains(name));
        assert!(received_harness(&target, name, None, None, None).is_err());
        let explicit =
            received_harness(&target, name, Some("antigravity"), Some(&family), Some(&agent))
                .unwrap();
        assert_eq!(explicit.as_deref(), Some("antigravity"), "{name} --as antigravity");
        let preflight =
            received_harness(&target, name, Some("antigravity"), Some(&family), None).unwrap();
        assert_eq!(preflight.as_deref(), Some("antigravity"), "{name} preflight --as antigravity");
        assert!(
            received_harness(&target, name, Some("codex"), Some(&family), Some(&agent)).is_err(),
            "{name} must not map onto codex"
        );
    }
}

#[test]
fn a_numbered_alias_needs_the_same_name_and_family_unless_explicitly_mapped()
-> serde_json::Result<()> {
    let cfg: Config = serde_json::from_value(json!({"harnesses": {
        "antigravity": {"argv": ["agy", "acp"]},
        "work": {"family": "antigravity-2", "argv": ["agy", "acp"]},
    }}))?;
    let select =
        |name, family, dest| received_harness(&cfg, name, dest, Some(family), Some("antigravity"));
    assert_eq!(select("work", "antigravity-2", None).ok(), Some(None));
    assert!(select("work", "antigravity-6", None).is_err());
    assert!(select("work", "antigravity", None).is_err());
    assert!(select("missing", "antigravity-2", None).is_err());
    assert_eq!(
        select("missing", "antigravity-2", Some("antigravity")).ok().flatten().as_deref(),
        Some("antigravity")
    );

    let alias_only: Config = serde_json::from_value(json!({"harnesses": {
        "antigravity-work": {"family": "antigravity-2", "argv": ["agy", "acp"]},
    }}))?;
    assert!(received_harness(&alias_only, "antigravity", None, None, Some("antigravity")).is_err());
    Ok(())
}
