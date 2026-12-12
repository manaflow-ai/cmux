use super::*;

fn none(_: &str) -> Option<String> {
    None
}

#[test]
fn a_gemini_launch_runs_its_shell_without_a_pty() {
    let mut env = BTreeMap::from([("HOME".to_owned(), "/Users/p".to_owned())]);
    keep_shell_off_ptys(&mut env, "gemini", none);
    assert_eq!(env.get(GEMINI_PTY_INFO).map(String::as_str), Some(CHILD_PROCESS));
    assert_eq!(env["HOME"], "/Users/p");
}

#[test]
fn the_launch_or_daemon_choice_wins() {
    let mut own = BTreeMap::from([(GEMINI_PTY_INFO.to_owned(), "lydell-node-pty".to_owned())]);
    keep_shell_off_ptys(&mut own, "gemini", none);
    assert_eq!(own[GEMINI_PTY_INFO], "lydell-node-pty");

    let mut inherited = BTreeMap::new();
    keep_shell_off_ptys(&mut inherited, "gemini", |k| {
        (k == GEMINI_PTY_INFO).then(|| "node-pty".to_owned())
    });
    assert!(!inherited.contains_key(GEMINI_PTY_INFO));
}

#[test]
fn other_agents_are_left_alone() {
    for family in ["antigravity", "claude", "codex", "opencode", "grok", ""] {
        let mut env = BTreeMap::new();
        keep_shell_off_ptys(&mut env, family, none);
        assert!(env.is_empty(), "{family}");
    }
}

#[test]
fn every_gemini_profile_shape_is_family_gemini() {
    // The spawn decides by `derive_family`: the bundled harness and a discovered binary land on
    // `gemini`, so each gets the variable.
    use crate::config::{HarnessKind, HarnessProfile, derive_family};
    for argv in [
        vec!["gemini", "--experimental-acp"],
        vec!["/Users/p/.local/bin/gemini", "--experimental-acp"],
    ] {
        let mut profile: HarnessProfile =
            serde_json::from_value(serde_json::json!({"argv": argv})).unwrap();
        profile.kind = HarnessKind::Acp;
        assert_eq!(derive_family("gemini", &profile), "gemini", "{argv:?}");
    }
}
