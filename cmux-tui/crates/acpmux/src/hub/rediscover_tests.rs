use super::*;

fn with_discovered(program: &str) -> Config {
    let mut cfg = Config::default();
    // Every other field takes its serde default, as a profile file that names only argv.
    let profile: crate::config::HarnessProfile =
        serde_json::from_value(serde_json::json!({"argv": [program, "acp"]})).unwrap();
    cfg.join_discovered([("antigravity".to_owned(), profile)].into());
    cfg
}

#[cfg(unix)]
#[test]
fn a_discovered_harness_whose_program_is_gone_is_stale() {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let agy = dir.path().join("agy");
    std::fs::write(&agy, "#!/bin/sh\n").unwrap();
    std::fs::set_permissions(&agy, std::fs::Permissions::from_mode(0o755)).unwrap();
    let cfg = with_discovered(agy.to_str().unwrap());
    assert!(!stale_discovered(&cfg, "antigravity"), "installed");
    std::fs::remove_file(&agy).unwrap();
    assert!(stale_discovered(&cfg, "antigravity"), "uninstalled");
    assert!(!stale_discovered(&cfg, "claude"), "not in the catalog");
}

#[test]
fn a_configured_or_bare_program_is_never_stale() {
    let cfg = with_discovered("agy");
    assert!(!stale_discovered(&cfg, "antigravity"), "a bare name resolves through PATH at spawn");
    let mut configured = with_discovered("/nonexistent/agy");
    configured.discovered.clear();
    assert!(!stale_discovered(&configured, "antigravity"), "the person's own profile stays theirs");
}
