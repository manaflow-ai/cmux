use super::*;

#[test]
fn update_pending_is_optional_both_ways() {
    let old = r#"{"agent_pid":1,"agent_running":false,"instance_id":null,"parked":false,"daemon":"running","daemon_pid":2,"fast_exits":0,"roles":[],"last_wake":"","wakes":1}"#;
    let mut s = Status::from_json(old).expect("an older agent's file reads");
    assert_eq!(s.update_pending, None);
    assert!(!s.to_json().contains("update_pending"), "absent when nothing waits");
    assert!(!s.summary().contains("update"));
    s.update_pending = Some(cmux_server_core::update_pending::UpdatePending {
        version: "2.0".into(),
        since: 7,
    });
    let v: serde_json::Value = serde_json::from_str(&s.to_json()).unwrap();
    assert_eq!(v["update_pending"], serde_json::json!({"version": "2.0", "since": 7}));
    assert!(s.summary().ends_with(", update available: 2.0 waits on busy sessions (since 7)"));
}

#[test]
fn parses_proc_files() {
    assert_eq!(parse_uptime("172800.55 340000.10\n"), Some(172800));
    assert_eq!(parse_mem_total_mib("MemTotal:        3984000 kB\nMemFree: 1 kB\n"), Some(3890));
    assert_eq!(parse_uptime(""), None);
}

#[test]
fn first_read_is_fresh_second_is_reused() {
    let dir = std::env::temp_dir().join(format!("cmux-host-facts-{}", std::process::id()));
    let marker = dir.join("first-agent-start");
    let _ = std::fs::remove_dir_all(&dir);
    let first = MachineFacts::read(&marker, 1000);
    assert!(!first.reused);
    assert_eq!(first.first_agent_start_unix, 1000);
    let second = MachineFacts::read(&marker, 5000);
    assert!(second.reused);
    assert_eq!(second.first_agent_start_unix, 1000);
    assert!(second.vcpus >= 1);
    let _ = std::fs::remove_dir_all(&dir);
}
