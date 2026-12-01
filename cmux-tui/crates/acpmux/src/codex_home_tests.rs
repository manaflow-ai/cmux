//! The home machine's pieces that need no hub: the setting, what is read of Codex's sign-in
//! file, and what an answer carries. The two-machine flows are `hub/codex_home_tests.rs`.

use super::*;

fn token(exp: i64, account: Option<&str>) -> String {
    use base64::Engine as _;
    let b64 = |v: Value| base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(v.to_string());
    let auth = account.map(|a| json!({"chatgpt_account_id": a})).unwrap_or_else(|| json!({}));
    let claims = json!({"exp": exp, "https://api.openai.com/auth": auth});
    format!("{}.{}.sig", b64(json!({"alg": "none"})), b64(claims))
}

#[test]
fn the_setting_is_automatic_off_or_a_machines_name() {
    assert_eq!(Choice::parse(None), Choice::Auto);
    for auto in ["", "  ", "auto", "Automatic"] {
        assert_eq!(Choice::parse(Some(&json!(auto))), Choice::Auto, "{auto:?}");
    }
    for off in ["off", "OFF", "none"] {
        assert_eq!(Choice::parse(Some(&json!(off))), Choice::Off, "{off:?}");
    }
    let named = Choice::parse(Some(&json!(" my-machine ")));
    assert_eq!(named, Choice::Named("my-machine".into()));
    assert!(named.allows("My-Machine") && named.allows("my-machine.example.test"));
    assert!(!named.allows("another") && !Choice::Off.allows("my-machine"));
    assert!(Choice::Auto.allows("anything"));
    // A value that is no string is the default, never a name.
    assert_eq!(Choice::parse(Some(&json!(true))), Choice::Auto);
}

#[test]
fn only_the_access_token_is_read_of_the_sign_in_file_and_only_it_is_answered() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("auth.json");
    let now = now_secs();
    let access = token(now + 3600, Some("acct-1"));
    let auth = json!({"OPENAI_API_KEY": null, "last_refresh": "2026-12-01T00:00:00Z", "tokens": {
        "id_token": "id-fixture", "access_token": access, "refresh_token": "rt-fixture-secret",
        "account_id": "acct-1"}});
    std::fs::write(&file, auth.to_string()).unwrap();
    let issued = read_access(&file).expect("a ChatGPT sign-in");
    assert_eq!((issued.account.as_str(), issued.expires_at), ("acct-1", now + 3600));
    assert_eq!(issued.left(now), 3600);
    let answered = answer(&issued);
    assert_eq!(answered.as_object().unwrap().len(), 3, "{answered}");
    let wire = answered.to_string();
    assert!(!wire.contains("rt-fixture-secret") && !wire.contains("id-fixture"), "{wire}");
    assert_eq!(parse_answer(&answered, now), Some(issued.clone()));
    // Its value is in no Debug output.
    assert!(!format!("{issued:?}").contains(&access));
    // The credential a start runs on is the carried token's shape, and names its life.
    let credential = issued.credential().expect("a launch credential");
    assert!(credential.is_chatgpt_plan());
    assert_eq!(held_left(&credential, now), Some(3600));

    // A key-only sign-in, no sign-in, and a token naming no account or no expiry: nothing.
    std::fs::write(&file, json!({"OPENAI_API_KEY": "sk-fixture"}).to_string()).unwrap();
    assert_eq!(read_access(&file), None);
    assert_eq!(read_access(&dir.path().join("missing.json")), None);
    assert_eq!(Issued::of(&token(now + 60, None)), None);
    assert_eq!(Issued::of("not-a-token"), None);
    // An answer whose token has expired is no answer; one with extra fields is read for its token.
    assert_eq!(parse_answer(&answer(&Issued::of(&token(now - 1, Some("a"))).unwrap()), now), None);
    assert_eq!(parse_answer(&json!({"accessToken": 7}), now), None);
}

#[test]
fn a_launch_credential_that_is_no_chatgpt_token_has_no_life_to_watch() {
    let key = AgentCredential::parse(&json!({"env": {"OPENAI_API_KEY": "sk-fixture-0123456789"}}));
    assert_eq!(held_left(&key.unwrap(), now_secs()), None);
}
