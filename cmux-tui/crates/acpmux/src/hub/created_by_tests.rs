use super::*;

fn env(pairs: &[(&str, &str)]) -> Vec<(String, String)> {
    pairs.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect()
}

#[test]
fn a_launchd_job_names_its_label() {
    let job =
        env(&[("HOME", "/Users/cmux"), ("XPC_SERVICE_NAME", "com.example.backup")]);
    assert_eq!(launchd_label(&job).as_deref(), Some("com.example.backup"));
}

#[test]
fn a_login_shell_or_an_app_names_no_job() {
    assert_eq!(launchd_label(&env(&[("XPC_SERVICE_NAME", "0")])), None);
    assert_eq!(
        launchd_label(&env(&[("XPC_SERVICE_NAME", "application.com.apple.Terminal.123")])),
        None
    );
    assert_eq!(launchd_label(&env(&[("PATH", "/bin")])), None);
    assert_eq!(launchd_label(&env(&[("XPC_SERVICE_NAME", "a\nb")])), None);
}

#[test]
fn a_systemd_service_names_its_unit() {
    assert_eq!(
        systemd_unit("0::/system.slice/ws-check.service\n").as_deref(),
        Some("ws-check.service")
    );
    let user = "0::/user.slice/user-1000.slice/user@1000.service/app.slice/backup.service";
    assert_eq!(systemd_unit(user).as_deref(), Some("backup.service"));
}

#[test]
fn an_ssh_login_names_no_unit() {
    assert_eq!(systemd_unit("0::/user.slice/user-1000.slice/session-3.scope"), None);
    assert_eq!(systemd_unit("0::/user.slice/user-1000.slice/user@1000.service/init.scope"), None);
    assert_eq!(systemd_unit(""), None);
}

#[test]
fn a_name_must_be_one_short_line() {
    assert_eq!(one_name(" backup.py ").as_deref(), Some("backup.py"));
    assert_eq!(one_name("two\nlines"), None);
    assert_eq!(one_name(&"x".repeat(MAX_NAME + 1)), None);
    assert_eq!(one_name(""), None);
}

#[test]
fn a_peer_stamp_with_a_malformed_by_is_dropped() {
    let ok = serde_json::json!({FIELD: {"kind": "script", "by": "backup.py", "via": "backup.service"}});
    let by = stamped(Some(&ok)).expect("well formed");
    assert_eq!(
        (by.by.as_deref(), by.via.as_deref()),
        (Some("backup.py"), Some("backup.service"))
    );
    let bad = serde_json::json!({FIELD: {"kind": "script", "by": "a\nb"}});
    assert_eq!(stamped(Some(&bad)), None);
}

#[test]
fn the_summary_shape_only_gains_keys() {
    let old = CreatedBy {
        kind: CreatorKind::Script,
        workspace: None,
        session: None,
        by: None,
        via: None,
    };
    assert_eq!(serde_json::to_value(&old).unwrap(), serde_json::json!({"kind": "script"}));
    let read: CreatedBy =
        serde_json::from_value(serde_json::json!({"kind": "agent", "session": "s"})).unwrap();
    assert_eq!((read.by, read.via), (None, None));
    let new = CreatedBy { by: Some("rotate.py".into()), via: Some("ai.x.y".into()), ..old };
    assert_eq!(
        serde_json::to_value(&new).unwrap(),
        serde_json::json!({"kind": "script", "by": "rotate.py", "via": "ai.x.y"})
    );
}

#[tokio::test]
async fn only_a_script_with_a_pid_is_looked_at() {
    let agent = CreatedBy {
        kind: CreatorKind::Agent,
        workspace: None,
        session: Some("s".into()),
        by: None,
        via: None,
    };
    assert_eq!(with_script_origin(agent.clone(), Some(std::process::id())).await, agent);
    let script = CreatedBy {
        kind: CreatorKind::Script,
        workspace: None,
        session: None,
        by: None,
        via: None,
    };
    assert_eq!(with_script_origin(script.clone(), None).await, script);
    // This test's own chain: the test binary is a plain executable, so it names one.
    let own = with_script_origin(script, Some(std::process::id())).await;
    assert_eq!(own.kind, CreatorKind::Script);
}
