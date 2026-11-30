use super::*;

#[test]
fn provider_flag_and_lines() {
    assert_eq!(agents(None).unwrap().len(), 3);
    assert_eq!(agents(Some("codex")).unwrap(), vec![Agent::Codex]);
    assert!(agents(Some("grok")).is_err());
    let report = json!({"ok": false, "providers": [
        {"provider": "claude", "signedIn": false, "removed": ["/h/.claude/.credentials.json"]},
        {"provider": "codex", "signedIn": null, "error": "codex is still signed in here: /h/.codex/auth.json"},
    ]});
    assert_eq!(
        lines(&report),
        [
            "claude: signed out (1 login file(s) removed)",
            "codex: NOT signed out: codex is still signed in here: /h/.codex/auth.json",
        ]
    );
}
