use super::*;
use std::os::unix::fs::PermissionsExt;

fn scratch(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("acpmux-agy-repair-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn executable(path: &Path) {
    std::fs::write(path, b"#!/bin/sh\necho 1.5.26\n").unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
}

#[test]
fn the_updaters_old_builds_go_once_the_new_agy_is_there() {
    let dir = scratch("bins");
    let bin = dir.join("agy");
    executable(&bin);
    for name in ["agy.1796707131237648000.old", "agy.2.old"] {
        executable(&dir.join(name));
    }
    // Not the updater's: kept.
    for name in ["agy.old", "agy.x1.old", "agy-helper", "agy.12.bak", "other.12.old"] {
        std::fs::write(dir.join(name), b"x").unwrap();
    }
    let stale = stale_binaries(&bin);
    assert_eq!(stale, vec![dir.join("agy.1796707131237648000.old"), dir.join("agy.2.old")]);
    let repaired = repair(Some(&bin), &[]);
    assert_eq!(repaired.removed.len(), 2);
    assert!(bin.exists(), "the live agy stays");
    assert!(dir.join("agy.old").exists() && dir.join("agy-helper").exists());
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn no_old_build_goes_while_agy_itself_is_missing_or_broken() {
    let dir = scratch("halfbin");
    let bin = dir.join("agy");
    executable(&dir.join("agy.7.old"));
    assert!(stale_binaries(&bin).is_empty(), "no agy: its old build may be all there is");
    std::fs::write(&bin, b"").unwrap();
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert!(stale_binaries(&bin).is_empty(), "an empty agy is half installed");
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_token_file_with_no_sign_in_goes_and_a_real_one_stays() {
    let good = scratch("good");
    std::fs::create_dir_all(good.join("antigravity-cli")).unwrap();
    std::fs::write(
        good.join("antigravity-cli/antigravity-oauth-token"),
        br#"{"token":"t","auth_method":"oauth","id_token_email":"a@b.c"}"#,
    )
    .unwrap();
    assert!(stale_tokens(&good).is_empty());

    let bad = scratch("bad");
    std::fs::create_dir_all(bad.join("antigravity-cli")).unwrap();
    std::fs::create_dir_all(bad.join("antigravity-acp")).unwrap();
    std::fs::write(bad.join("antigravity-cli/antigravity-oauth-token"), b"").unwrap();
    std::fs::write(bad.join("antigravity-acp/acp_token.json"), b"{}").unwrap();
    assert_eq!(stale_tokens(&bad).len(), 2);
    let repaired = repair(None, &[good.clone(), bad.clone()]);
    assert_eq!(repaired.removed.len(), 2);
    assert!(good.join("antigravity-cli/antigravity-oauth-token").exists());
    assert!(!crate::agent_login::signed_in_at(crate::agent_login::Agent::Antigravity, &bad));
    let _ = std::fs::remove_dir_all(&good);
    let _ = std::fs::remove_dir_all(&bad);
}

#[test]
fn what_counts_as_a_sign_in() {
    assert!(holds_sign_in(br#"{"token":"x"}"#));
    assert!(holds_sign_in(br#"{"access_token":"x"}"#));
    assert!(!holds_sign_in(br#"{"token":""}"#));
    assert!(!holds_sign_in(br#"{"token":null}"#));
    assert!(!holds_sign_in(b"{}"));
    assert!(!holds_sign_in(b""));
    assert!(!holds_sign_in(b"not json"));
    assert!(!holds_sign_in(b"[1]"));
}
