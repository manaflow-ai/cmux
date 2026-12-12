use super::*;

#[test]
fn the_token_goes_only_to_a_tailnet_or_loopback_controller() {
    for url in [
        "http://100.89.225.106:18765/v1/artifacts/sha256:ab/url",
        "http://127.0.0.1:18765/v1/channels/x",
        "http://localhost:1/",
        "http://controller.tail1234.ts.net/v1/channels/x",
        "http://[::1]:8/",
    ] {
        assert!(tailnet_or_loopback(url), "{url}");
    }
    for url in [
        "https://example.com/v1/channels/x",
        "http://100.128.0.1/",
        "http://100.63.255.1/",
        "http://10.0.0.1/",
        "http://ts.net.example.com/",
        "file:///etc/passwd",
        "not a url",
    ] {
        assert!(!tailnet_or_loopback(url), "{url}");
    }
}

#[cfg(unix)]
#[test]
fn the_token_file_must_be_a_0600_regular_file_with_one_token() {
    use std::os::unix::fs::PermissionsExt;
    let dir = std::env::temp_dir().join(format!("acpmux-pt-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let file = dir.join("profile-token");
    let set =
        |mode: u32| std::fs::set_permissions(&file, std::fs::Permissions::from_mode(mode)).unwrap();
    std::fs::write(&file, "cmuxpt_abc123\n").unwrap();
    set(0o600);
    assert_eq!(read(&file).as_deref(), Some("cmuxpt_abc123"));
    set(0o644);
    assert_eq!(read(&file), None, "group or world readable");
    set(0o600);
    let link = dir.join("link");
    std::os::unix::fs::symlink(&file, &link).unwrap();
    assert_eq!(read(&link), None, "a symlink");
    std::fs::write(&file, "ghp_notours\n").unwrap();
    assert_eq!(read(&file), None, "not a profile token");
    std::fs::write(&file, "cmuxpt_a\ncmuxpt_b\n").unwrap();
    assert_eq!(read(&file), None, "more than one token");
    assert_eq!(read(&dir.join("missing")), None);
    let _ = std::fs::remove_dir_all(&dir);
}
