use super::*;

#[test]
fn launchers_by_file_name_and_prefix() {
    let gw = fixture();
    assert!(gw.is_launcher("gw"));
    assert!(gw.is_launcher("/opt/bin/gw"));
    assert!(gw.is_launcher("/home/a/.local/bin/claude-gw"));
    assert!(gw.is_launcher("claude-gw-pipe"));
    assert!(!gw.is_launcher("claude"));
    assert!(!gw.is_launcher("claude-gwx"));
    assert!(!gw.is_launcher("/usr/local/bin/gw-helper"));
}

#[test]
fn gateway_urls() {
    let gw = fixture();
    assert!(gw.is_url("http://model-gateway.example.net:4016"));
    assert!(gw.is_url("http://100.89.1.2:4016/v1"));
    assert!(!gw.is_url("https://api.anthropic.com"));
    assert!(!gw.is_url("http://127.0.0.1:1"));
    assert!(!gw.is_url("http://some-mac-mini:31415"));
    // A loopback relay whose every route is the gateway.
    assert!(gw.is_url("http://127.0.0.1:4026"));
    assert!(gw.is_url("http://localhost:4026/"));
    assert!(!gw.is_url("http://10.0.0.5:4026"));
}

#[test]
fn no_deployment_names_nothing() {
    let gw = parse("");
    assert_eq!(gw, Gateway::default());
    assert!(!gw.is_launcher("claude-gw"));
    assert!(!gw.is_url("http://model-gateway:4016"));
    assert!(!gw.is_url("http://127.0.0.1:4026"));
    assert_eq!(gw.display_name(), "Model gateway");
    assert_eq!(gw.pool_cache_path(), None);
}

#[test]
fn a_deployment_file_parses() {
    let gw = parse(r#"{"name": "Team", "launchers": ["x"], "hostLabels": ["gwhost"], "priorityHeader": "X-P"}"#);
    assert_eq!(gw.display_name(), "Team");
    assert!(gw.is_launcher("/bin/x"));
    assert!(gw.is_url("https://gwhost.example"));
    assert_eq!(gw.priority_header.as_deref(), Some("X-P"));
}
