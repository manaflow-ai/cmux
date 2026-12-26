//! Rollback tolerance of the launch key file (lane c-survive, routed from
//! c-persist). A newer build may add a field to `launch-keys.json`. An older
//! build that the person rolls back to read such a file as not trusted, made
//! new keys and wrote them over the file, so the credential in every
//! surviving terminal's environment stopped verifying. Its keys are kept now,
//! and a rotation keeps the fields it does not know.

use super::*;

fn key_dir(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "cmux-launch-keys-{name}-{}-{}",
        std::process::id(),
        new_kid().unwrap()
    ));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn terminal_claims() -> Claims {
    Claims {
        v: 1,
        host: "host".into(),
        terminal: Some("terminal-1".into()),
        acp_session: None,
        agent: None,
        helper: None,
        iat: 1,
    }
}

/// Rewrite the key file the way a newer build might: one more top-level field
/// and one more field in `last_rotation`.
#[cfg(unix)]
fn add_newer_fields(path: &Path) -> serde_json::Value {
    use std::os::unix::fs::PermissionsExt;
    let mut stored: serde_json::Value =
        serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    stored["rotated_at_ms"] = serde_json::json!(1_700_000_000_000u64);
    stored["last_rotation"] = serde_json::json!({
        "idempotency_key": "rotate-1",
        "kid": stored["current"].clone(),
        "actor": "terminal:terminal-1",
    });
    std::fs::write(path, serde_json::to_vec(&stored).unwrap()).unwrap();
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).unwrap();
    stored
}

#[cfg(unix)]
#[test]
fn a_key_file_with_a_newer_field_keeps_its_keys() {
    let dir = key_dir("newer-field");
    let path = dir.join(KEY_DIRECTORY).join(KEY_FILE);
    let first = LaunchIdentity::load(Some(&dir));
    let credential = first.mint(&terminal_claims()).unwrap();
    let written = add_newer_fields(&path);

    let rolled_back = LaunchIdentity::load(Some(&dir));
    assert_eq!(
        rolled_back.verify(&credential).ok(),
        Some(terminal_claims()),
        "a surviving terminal's credential stopped verifying after a rollback"
    );
    let on_disk: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(on_disk, written, "the start rewrote a key file it could read");

    // A rotation keeps the previous key and every field this build does not know.
    let (kid, repeated) = rolled_back.rotate("rotate-2").unwrap();
    assert!(!repeated);
    assert_eq!(rolled_back.verify(&credential).ok(), Some(terminal_claims()));
    let rotated: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    assert_eq!(rotated["current"], kid.as_str(), "{rotated}");
    assert_eq!(rotated["rotated_at_ms"], written["rotated_at_ms"], "{rotated}");
    std::fs::remove_dir_all(dir).unwrap();
}

fn helper_claims() -> Claims {
    Claims { terminal: None, helper: Some("hk-0a1b2c".into()), ..terminal_claims() }
}

#[test]
fn a_credential_names_a_helper() {
    let identity = LaunchIdentity::load(None);
    let credential = identity.mint(&helper_claims()).expect("a helper credential");
    assert_eq!(identity.verify(&credential).ok(), Some(helper_claims()));
    assert!(names_helper(&credential));
    let terminal = identity.mint(&terminal_claims()).unwrap();
    assert!(!names_helper(&terminal));
    for junk in ["", "cmuxlc1", "cmuxlc1.k.not-base64!.x", "other.k.e30.x"] {
        assert!(!names_helper(junk), "{junk}");
    }
    // The claims carry the helper's key and no level: the level is the
    // grant table's.
    let body = credential.split('.').nth(2).unwrap();
    let claims: serde_json::Value =
        serde_json::from_slice(&URL_SAFE_NO_PAD.decode(body).unwrap()).unwrap();
    let mut members: Vec<&str> = claims.as_object().unwrap().keys().map(String::as_str).collect();
    members.sort_unstable();
    assert_eq!(members, ["helper", "host", "iat", "v"], "{claims}");
}

#[test]
fn a_credential_names_exactly_one_subject() {
    let identity = LaunchIdentity::load(None);
    let none = Claims { terminal: None, ..terminal_claims() };
    let two = Claims { helper: Some("hk".into()), ..terminal_claims() };
    let with_session = Claims { acp_session: Some("acp-1".into()), ..helper_claims() };
    let with_agent = Claims { agent: Some("agent_x".into()), ..helper_claims() };
    let bad_key = Claims { helper: Some("a helper/path".into()), ..helper_claims() };
    let empty_key = Claims { helper: Some(String::new()), ..helper_claims() };
    for claims in [none, two, with_session, with_agent, bad_key, empty_key] {
        assert_eq!(identity.mint(&claims), None, "{claims:?}");
    }
}

/// A daemon built before `helper` existed knows these members only. It
/// refuses a helper's credential outright (its claims do not parse), so a
/// helper gets nothing from a daemon that has no grant table.
#[test]
fn an_older_daemon_refuses_a_helper_credential() {
    #[derive(Debug, serde::Deserialize)]
    #[serde(deny_unknown_fields)] // skew: strict (the older daemon's own shape, in a test)
    #[allow(dead_code, reason = "the shape is the test")]
    struct OlderClaims {
        v: u8,
        host: String,
        terminal: Option<String>,
        acp_session: Option<String>,
        agent: Option<String>,
        iat: u64,
    }
    let helper = serde_json::to_vec(&helper_claims()).unwrap();
    assert!(serde_json::from_slice::<OlderClaims>(&helper).is_err());
    let terminal = serde_json::to_vec(&terminal_claims()).unwrap();
    assert!(serde_json::from_slice::<OlderClaims>(&terminal).is_ok());
    // And this build refuses a claim it does not know, the same way.
    let mut newer = serde_json::to_value(helper_claims()).unwrap();
    newer["scope"] = serde_json::json!("everything");
    assert!(serde_json::from_value::<Claims>(newer).is_err());
}
