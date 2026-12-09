use std::fs;

use super::*;
use crate::tests::context;
use crate::{Action, Plan, run_with_context};

#[test]
fn a_program_word_names_its_agent_and_never_a_shimmed_one() {
    let agy = resume_offer_agent("agy").expect("agy is Antigravity");
    assert_eq!((agy.id, agy.name), ("antigravity", "Antigravity"));
    assert_eq!(
        resume_offer_agent("/opt/homebrew/bin/gemini").map(|agent| agent.id),
        Some("gemini")
    );
    assert_eq!(resume_offer_agent("opencode").map(|agent| agent.id), Some("opencode"));
    // The cmux shims hook every Claude Code and Codex session.
    assert_eq!(resume_offer_agent("claude"), None);
    assert_eq!(resume_offer_agent("/usr/local/bin/codex"), None);
    // Not an agent, an empty word, a word that only ends like one.
    assert_eq!(resume_offer_agent("ls"), None);
    assert_eq!(resume_offer_agent(""), None);
    assert_eq!(resume_offer_agent("notagy"), None);
}

#[test]
fn every_offered_agent_has_a_name_of_its_own() {
    for provider in offered_providers() {
        let agent = resume_offer_agent(provider.binary).expect("its binary names it");
        assert_ne!(agent.name, "this agent", "{} has no name", provider.id);
    }
}

#[cfg(unix)]
#[test]
fn an_agent_is_offered_until_its_hooks_are_installed() {
    let root = tempfile::tempdir().unwrap();
    let context = context(root.path());
    assert!(needs_offer("antigravity", &context), "no hooks yet: offered");
    let plan = Plan { action: Action::Install, providers: vec!["agy".into()] };
    let result = run_with_context(&plan, &context);
    assert!(!result.failed, "{}", result.value);
    assert!(!needs_offer("antigravity", &context), "installed: not offered");
    // Never Claude Code or Codex, and never an id no provider has.
    assert!(!needs_offer("claude", &context));
    assert!(!needs_offer("codex", &context));
    assert!(!needs_offer("nope", &context));
}

#[cfg(unix)]
#[test]
fn a_config_cmux_did_not_write_is_not_offered() {
    let root = tempfile::tempdir().unwrap();
    let context = context(root.path());
    let path = context.home.join(".gemini/config/hooks.json");
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    // A symlink in place of the file: install would refuse it.
    std::os::unix::fs::symlink(root.path().join("elsewhere.json"), &path).unwrap();
    assert!(!needs_offer("antigravity", &context));
}
