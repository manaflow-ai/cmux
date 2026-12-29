use super::*;

#[test]
fn paths_read_as_foundation_reads_them() {
    assert_eq!(last_component("/bin/zsh"), "zsh");
    assert_eq!(last_component("zsh"), "zsh");
    assert_eq!(last_component("/usr/bin/"), "bin");
    assert_eq!(last_component("/"), "/");
    assert_eq!(parent_path("/a/b/ghostty"), "/a/b");
    assert_eq!(parent_path("/ghostty"), "/");
    assert_eq!(parent_path("ghostty"), "");
    assert_eq!(join("/s/", "a/b/"), "/s/a/b");
}

#[test]
fn call_bytes_matches_call_and_error_precedence() {
    let cases = [
        ("reap_grace_probes", b"{}".as_slice()),
        ("daemon_identity_keys", b"  { } ".as_slice()),
        ("channel_bundle_ids", b"".as_slice()),
        ("says_disk_full", br#"{"text":"Write failed: ENOSPC on /tmp"}"#),
        ("says_disk_full", br#"{"text":"all good"}"#),
        ("launch_gate_backoff_ms", br#"{"failedInARow":3}"#),
        ("session_name", br#"{"tag":"..my/tag--1.."}"#),
        (
            "build_commit_from_version_text",
            br#"{"text":"cmux 0.1.0 (deadbeef1234; ghostty)"}"#,
        ),
        (
            "shell_integration_shell",
            br#"{"integration":{"mode":"detect"},"shell":"/bin/zsh"}"#,
        ),
        (
            "terminal_filter",
            br#"{"environment":{"PATH":"/bin","CMUX_FOO":"1","CMUX_SOCKET":"x","CMUX_API_TOKEN":"s","XDG_CONFIG_HOME":"/c","HOME":"/h","MY_KEY":"k"}}"#,
        ),
    ];
    for (op, raw) in cases {
        let val: serde_json::Value = if raw.is_empty() {
            serde_json::json!({})
        } else {
            serde_json::from_slice(raw).unwrap()
        };
        let expected = ops::call(op, &val).unwrap();
        let got_bytes = ops::call_bytes(op, raw).unwrap();
        let got: serde_json::Value = serde_json::from_slice(&got_bytes).unwrap();
        assert_eq!(got, expected, "op={op} raw={}", String::from_utf8_lossy(raw));
    }
    assert_eq!(ops::call_bytes("unknown_op", b"{}"), Err(ops::OpError::Unknown));
    assert_eq!(ops::call_bytes("unknown_op", b"not json"), Err(ops::OpError::Invalid));
    assert_eq!(ops::call_bytes("unknown_op", b"[]"), Err(ops::OpError::Invalid));
    assert_eq!(ops::call_bytes("reap_grace_probes", b"[]"), Err(ops::OpError::Invalid));
    assert_eq!(ops::call_bytes("reap_grace_probes", b"{bad"), Err(ops::OpError::Invalid));
}

#[test]
fn hot_path_helpers_match_edge_cases() {
    // Lines chunked splitting + MAX_LINE truncation
    let mut splitter = lines::Lines::new();
    assert_eq!(splitter.push(b"alpha\nbeta"), vec!["alpha"]);
    assert_eq!(splitter.push(b"_cont\ngamma\n"), vec!["beta_cont", "gamma"]);
    let huge = vec![b'x'; lines::MAX_LINE + 128];
    assert!(splitter.push(&huge).is_empty());
    let done = splitter.finish();
    assert_eq!(done.len(), 1);
    assert_eq!(done[0].len(), lines::MAX_LINE);

    // says_disk_full ASCII + Unicode fallback
    for s in [
        "No Space Left On Device",
        "IO error (os error 28)",
        "SQLITE_FULL / ENOSPC",
        "The DISK IS FULL right now",
        "disk full",
        "dis\u{212A} full", // Kelvin sign -> 'k'
    ] {
        assert!(failure::says_disk_full(s), "expected true for {s:?}");
    }
    assert!(!failure::says_disk_full("connection refused"));

    // terminal_env credential / allowlist edge cases
    assert!(terminal_env::is_credential("CMUX_API_TOKEN"));
    assert!(terminal_env::is_credential("foo_key"));
    assert!(terminal_env::is_credential("CMUX_SECRET_VALUE"));
    assert!(!terminal_env::is_credential("CMUX_KEYBOARD_MODE"));
    assert!(terminal_env::is_allowed("PATH"));
    assert!(terminal_env::is_allowed("LC_ALL"));
    assert!(terminal_env::is_allowed("CMUX_FEATURE"));
    assert!(!terminal_env::is_allowed("CMUX_SOCKET"));
    assert!(!terminal_env::is_allowed("CMUX_AUTH_TOKEN"));
    assert!(!terminal_env::is_allowed("HOME"));

    // login_env marker search with partial marker noise
    let payload = b"chatter\n__CMUX_NEXT_LOGIN_ENV__nope\n__CMUX_NEXT_LOGIN_ENV__\nPATH=/usr/bin\0LANG=en_US.UTF-8\0";
    let env = login_env::accept(0, payload).unwrap();
    assert_eq!(env.get("PATH").map(String::as_str), Some("/usr/bin"));
    assert_eq!(env.get("LANG").map(String::as_str), Some("en_US.UTF-8"));
}
