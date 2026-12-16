use super::*;

#[test]
fn every_audited_harness_answers_and_only_a_real_floor_prompts() {
    for family in AUDITED {
        // A current install never needs an update, whatever the family.
        assert!(!update_needed(Some("999.0.0"), minimum(family)), "{family}");
        // No version read: no prompt.
        assert!(!update_needed(None, minimum(family)), "{family}");
    }
    // Claude Code's floor is `claude auth` (2.1.41): a current one never asks for an update
    // (Leo saw "Update Claude Code" on 2.1.337), one without `claude auth` does.
    assert_eq!(minimum("claude"), Some("2.1.41"));
    assert!(!update_needed(Some("2.1.337"), minimum("claude")));
    assert!(!update_needed(Some("2.1.41"), minimum("claude")));
    assert!(update_needed(Some("2.1.40"), minimum("claude")));
    assert!(update_needed(Some("2.0.5"), minimum("claude")));
    assert_eq!(minimum("antigravity"), Some("1.5.0"));
    assert!(update_needed(Some("1.4.9"), minimum("antigravity")));
    assert!(!update_needed(Some("1.5.0"), minimum("antigravity")));
    assert!(!update_needed(Some("1.5.26"), minimum("antigravity")));
    assert!(update_needed(Some("0.120.0"), minimum("codex")));
    assert!(!update_needed(Some("0.174.0"), minimum("codex")));
}

#[test]
fn a_version_that_cannot_compare_never_prompts() {
    assert!(!update_needed(Some("0.0.0-next-17403"), Some("1.5.0")));
    assert!(!update_needed(Some("garbage"), Some("1.5.0")));
}
