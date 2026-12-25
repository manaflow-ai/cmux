use super::*;

fn which(name: &str) -> Option<String> {
    (name == "codex").then(|| "/opt/bin/codex".to_owned())
}

/// The cmux ACP installer's own codex-acp (an `~/.acpx` entry under
/// `~/.local/share/cmux-acp/`) gives way to the in-process bridge: it picked
/// another model than the config named and asked a second model to title every
/// chat (user 2026-10-20). It stays reachable as `codex-acp`.
#[test]
fn a_retired_cmux_acp_codex_import_gives_way_to_the_bridge() {
    let acpx = r#"{"agents": {"codex": {"argv": ["/Users/me/.local/share/cmux-acp/current/bin/codex-acp"]}}}"#;
    let found = discover_harnesses_from(Some(acpx), &which);
    assert_eq!(found["codex"].argv, ["/opt/bin/codex", "app-server"]);
    assert_eq!(found[CODEX_ACP].argv, ["/Users/me/.local/share/cmux-acp/current/bin/codex-acp"]);
}

/// An adapter of the person's own (anywhere else) stays `codex`.
#[test]
fn a_persons_own_codex_import_stays_theirs() {
    let acpx = r#"{"agents": {"codex": {"argv": ["/Users/me/bin/my-codex-adapter"]}}}"#;
    let found = discover_harnesses_from(Some(acpx), &which);
    assert_eq!(found["codex"].argv, ["/Users/me/bin/my-codex-adapter"]);
}

fn which_with_sr2(name: &str) -> Option<String> {
    match name {
        "codex" => Some("/opt/bin/codex".to_owned()),
        "sr2" => Some("/opt/bin/sr2".to_owned()),
        _ => None,
    }
}

/// With `sr2` on PATH, `codex-sr2` runs the bridge through sr2's launcher and joins the
/// `codex` family, so a cmux agent can reach the gateway while the person's own
/// `~/.codex/config.toml` stays stock (user 2026-12-14).
#[test]
fn sr2_on_path_adds_codex_sr2_in_the_codex_family() {
    let found = discover_harnesses_from(None, &which_with_sr2);
    let sr2 = &found[CODEX_SR2];
    assert_eq!(sr2.argv, ["/opt/bin/sr2", "codex", "app-server"]);
    assert_eq!(sr2.family.as_deref(), Some("codex"));
    assert!(crate::codex_app_server::is_profile_launcher(&sr2.argv));
    assert_eq!(found["codex"].argv, ["/opt/bin/codex", "app-server"]);
}

/// No sr2, or no codex: no `codex-sr2`.
#[test]
fn codex_sr2_needs_both_sr2_and_codex() {
    assert!(!discover_harnesses_from(None, &which).contains_key(CODEX_SR2));
    let only_sr2 = |n: &str| (n == "sr2").then(|| "/opt/bin/sr2".to_owned());
    assert!(!discover_harnesses_from(None, &only_sr2).contains_key(CODEX_SR2));
}

/// A second codex profile never takes `-m codex` by itself: only a `prefer` list sends
/// the family to sr2.
#[test]
fn codex_sr2_is_used_only_when_preferred() {
    let mut cfg = crate::config::Config {
        harnesses: discover_harnesses_from(None, &which_with_sr2),
        ..Default::default()
    };
    assert_eq!(cfg.resolve_harness("codex").unwrap(), "codex");
    cfg.defaults.insert(
        "codex".into(),
        crate::config::SessionDefaults {
            prefer: vec![CODEX_SR2.into(), "codex".into()],
            ..Default::default()
        },
    );
    assert_eq!(cfg.resolve_harness("codex").unwrap(), CODEX_SR2);
}
