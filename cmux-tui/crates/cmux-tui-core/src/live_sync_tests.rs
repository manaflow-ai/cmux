use super::*;

#[test]
fn frame_command_is_exact() {
    assert_eq!(frame_command(r#"{"id":1,"cmd":"sync.live","root":"/a"}"#), Some(SERVE));
    assert_eq!(frame_command(r#"{"id":1,"cmd":"sync.lives"}"#), None);
    assert_eq!(frame_command(r#"{"protocol":1,"cmd":"sync.live"}"#), None);
    assert_eq!(frame_command(r#"{"cmd":"projection.serve","x":"sync.live"}"#), None);
}

#[test]
fn resolve_keeps_inside_roots() {
    let base = std::env::temp_dir().join(format!("cmux-live-sync-resolve-{}", std::process::id()));
    std::fs::create_dir_all(&base).unwrap();
    let base = std::fs::canonicalize(&base).unwrap();
    let allowed = base.join("work");
    std::fs::create_dir_all(&allowed).unwrap();
    let outside = base.join("other");
    std::fs::create_dir_all(&outside).unwrap();
    let roots = vec![allowed.clone()];
    let made = resolve(allowed.join("new/chat").to_str().unwrap(), &roots).unwrap();
    assert_eq!(made, allowed.join("new/chat"));
    assert!(made.is_dir());
    assert_eq!(resolve("relative", &roots).unwrap_err().code, "sync.bad_request");
    let dotdot = format!("{}/../other", allowed.display());
    assert_eq!(resolve(&dotdot, &roots).unwrap_err().code, "sync.bad_request");
    assert_eq!(resolve(outside.to_str().unwrap(), &roots).unwrap_err().code, "sync.denied");
    std::os::unix::fs::symlink(&outside, allowed.join("link")).unwrap();
    let through = allowed.join("link/x");
    assert_eq!(resolve(through.to_str().unwrap(), &roots).unwrap_err().code, "sync.denied");
    std::fs::remove_dir_all(&base).unwrap();
}
