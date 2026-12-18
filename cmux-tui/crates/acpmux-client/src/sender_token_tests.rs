use super::*;
use serde_json::json;

#[cfg(unix)]
fn home_with(token: &str, mode: u32) -> tempfile::TempDir {
    use std::os::unix::fs::PermissionsExt;
    let home = tempfile::tempdir().unwrap();
    let path = path_in(home.path());
    std::fs::write(&path, token).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode)).unwrap();
    home
}

/// A Chief's shell runs with its own daemon's home, and the app's daemon keeps another; its
/// socket may be outside its home (`ACPMUX_SOCKET`). The token a client presents is the one in
/// the home the daemon it reached named, never the client's own.
#[cfg(unix)]
#[test]
fn a_client_presents_the_token_of_the_home_its_daemon_named() {
    let token = "ab".repeat(32);
    let home = home_with(&token, 0o600);
    let reply = json!({"_meta": {"acpmux": {"features": ["senderToken"],
                                            "home": home.path().to_str().unwrap()}}});
    assert_eq!(for_initialize(&reply), Some(token.clone()));
    // Listed as a stable capability counts too.
    let reply = json!({"_meta": {"acpmux": {"capabilities": ["senderToken"],
                                            "home": home.path().to_str().unwrap()}}});
    assert_eq!(for_initialize(&reply), Some(token));
}

#[cfg(unix)]
#[test]
fn no_token_goes_to_a_daemon_that_would_keep_it_or_named_no_home() {
    let home = home_with(&"cd".repeat(32), 0o600);
    let at = home.path().to_str().unwrap();
    let keeps = json!({"_meta": {"acpmux": {"features": ["other"], "home": at}}});
    assert_eq!(for_initialize(&keeps), None, "a daemon without the feature stores what it gets");
    let unnamed = json!({"_meta": {"acpmux": {"features": ["senderToken"]}}});
    assert_eq!(for_initialize(&unnamed), None);
    let relative = json!({"_meta": {"acpmux": {"features": ["senderToken"], "home": "amx"}}});
    assert_eq!(for_initialize(&relative), None);
}

#[cfg(unix)]
#[test]
fn a_token_file_others_could_read_or_a_malformed_one_is_never_presented() {
    let open = home_with(&"ef".repeat(32), 0o644);
    assert_eq!(of_home(open.path()), None);
    let short = home_with("abc", 0o600);
    assert_eq!(of_home(short.path()), None);
    let missing = tempfile::tempdir().unwrap();
    assert_eq!(of_home(missing.path()), None);
}
