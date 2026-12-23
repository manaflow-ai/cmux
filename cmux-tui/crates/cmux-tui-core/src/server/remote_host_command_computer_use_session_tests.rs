use super::*;

fn caller(verified_app: bool) -> Caller {
    Caller { verified_app, peer_pid: None, peer_token: None }
}

#[test]
fn stop_and_spotlight_are_open_to_local_callers_and_resume_needs_the_app() {
    let stop = json!({"action": "stop", "session": "s1"});
    let spotlight = json!({"action": "spotlight", "session": "s1"});
    let resume = json!({"action": "resume", "session": "s1"});
    assert!(computer_use_session(&caller(false), &stop).is_ok());
    assert!(computer_use_session(&caller(false), &spotlight).is_ok());
    let refused = computer_use_session(&caller(false), &resume).unwrap_err();
    assert_eq!(refused.code, ORIGIN_FORBIDDEN);
    assert!(computer_use_session(&caller(true), &resume).is_ok());
}

/// Show Window (the menu bar's `raise_window`) brings the agent's app to
/// the front: the cmux app may ask, another local connection may not.
#[test]
fn raise_window_needs_the_app() {
    let raise = json!({"action": "raise_window", "session": "s1"});
    assert!(computer_use_session(&caller(true), &raise).is_ok());
    let refused = computer_use_session(&caller(false), &raise).unwrap_err();
    assert_eq!(refused.code, ORIGIN_FORBIDDEN);
}

#[test]
fn a_session_and_a_known_action_are_required() {
    for params in [
        json!({"action": "stop"}),
        json!({"action": "stop", "session": ""}),
        json!({"action": "stop", "session": "x".repeat(257)}),
        json!({"action": "end", "session": "s1"}),
    ] {
        assert_eq!(computer_use_session(&caller(true), &params).unwrap_err().code, "bad_request");
    }
}

#[test]
fn iphone_mirroring_is_the_verified_apps_only_and_names_a_known_op() {
    let window = json!({"op": "window"});
    assert!(computer_use_iphone_mirroring(&caller(true), &window).is_ok());
    assert!(
        computer_use_iphone_mirroring(&caller(true), &json!({"op": "perform", "steps": []}))
            .is_ok()
    );
    let refused = computer_use_iphone_mirroring(&caller(false), &window).unwrap_err();
    assert_eq!(refused.code, ORIGIN_FORBIDDEN);
    for params in [json!({}), json!({"op": "delete"})] {
        assert_eq!(
            computer_use_iphone_mirroring(&caller(true), &params).unwrap_err().code,
            "bad_request"
        );
    }
}

#[test]
fn iphone_bluetooth_is_the_verified_apps_only_and_names_a_known_op() {
    let ops = [
        "start",
        "connect",
        "write",
        "capture",
        "capture_watch",
        "camera_status",
        "camera_request",
    ];
    for op in ops {
        assert!(computer_use_iphone_bluetooth(&caller(true), &json!({ "op": op })).is_ok());
    }
    // The Camera ask pops macOS's dialog: the verified app only (the app asks for an agent's
    // first iPhone Use action and for the person's Allow Camera).
    for op in ["camera_status", "camera_request"] {
        let refused = computer_use_iphone_bluetooth(&caller(false), &json!({ "op": op }));
        assert_eq!(refused.unwrap_err().code, ORIGIN_FORBIDDEN);
    }
    let connect = json!({"op": "connect", "address": "AA:BB:CC:DD:EE:FF"});
    let refused = computer_use_iphone_bluetooth(&caller(false), &connect).unwrap_err();
    assert_eq!(refused.code, ORIGIN_FORBIDDEN);
    // A live screen hands out a frame port: the verified app only, too.
    let watch = json!({"op": "capture_watch", "udid": "u", "device_name": "iPhone"});
    assert_eq!(
        computer_use_iphone_bluetooth(&caller(false), &watch).unwrap_err().code,
        ORIGIN_FORBIDDEN
    );
    for params in [json!({}), json!({"op": "pair"}), json!({"op": "window"})] {
        assert_eq!(
            computer_use_iphone_bluetooth(&caller(true), &params).unwrap_err().code,
            "bad_request"
        );
    }
}

/// A launcher whose worker cannot start here.
struct NoWorker;

impl crate::computer_use_host::Launcher for NoWorker {
    fn launch(
        &self,
        _log: &std::path::Path,
    ) -> Result<crate::computer_use_host::WorkerProcess, String> {
        Err("no desktop in this test".into())
    }
}

/// Where cmux Remote runs the worker (a DEV build), the daemon runs none and forwards
/// `computer_use.iphone_mirroring` to cmux Remote; where it runs its own (Release, NIGHTLY), the
/// request goes there, and a refusal reads as cmux Remote's ("<code>: <message>").
#[test]
fn iphone_mirroring_goes_to_the_daemons_own_worker_when_it_runs_one() {
    let own = crate::computer_use_host::ComputerUseHost::default();
    assert!(own_iphone_mirroring(&own, json!({"op": "window"})).is_none());

    let dir = std::env::temp_dir().join(format!("rhc-mirror-{}", std::process::id()));
    let paths = crate::computer_use_host::Paths {
        endpoint: dir.join("cu.sock").display().to_string(),
        state: dir.join("state"),
        log: dir.join("worker.log"),
    };
    own.configure(
        paths,
        std::sync::Arc::new(NoWorker),
        "box".into(),
        cmux_computer_use::policy::PolicyConfig::default(),
        crate::computer_use_host::config::Source::Settings,
    );
    let refused = own_iphone_mirroring(&own, json!({"op": "window"}))
        .expect("the daemon's own worker serves it")
        .unwrap_err();
    assert_eq!(error_code(&refused).as_deref(), Some(UNAVAILABLE));
    assert_eq!(refused.to_string(), "unavailable: no desktop in this test");
    let _ = std::fs::remove_dir_all(&dir);
}

/// As iPhone Mirroring: where the daemon runs its own worker, `computer_use.iphone_bluetooth`
/// goes there (no cmux Remote in Release and NIGHTLY), and a refusal reads "<code>: <message>".
#[test]
fn iphone_bluetooth_goes_to_the_daemons_own_worker_when_it_runs_one() {
    let own = crate::computer_use_host::ComputerUseHost::default();
    assert!(own_iphone_bluetooth(&own, json!({"op": "start", "record": "01"})).is_none());

    let dir = std::env::temp_dir().join(format!("rhc-bt-{}", std::process::id()));
    let paths = crate::computer_use_host::Paths {
        endpoint: dir.join("cu.sock").display().to_string(),
        state: dir.join("state"),
        log: dir.join("worker.log"),
    };
    own.configure(
        paths,
        std::sync::Arc::new(NoWorker),
        "box".into(),
        cmux_computer_use::policy::PolicyConfig::default(),
        crate::computer_use_host::config::Source::Settings,
    );
    let refused = own_iphone_bluetooth(&own, json!({"op": "start", "record": "01"}))
        .expect("the daemon's own worker serves it")
        .unwrap_err();
    assert_eq!(error_code(&refused).as_deref(), Some(UNAVAILABLE));
    assert_eq!(refused.to_string(), "unavailable: no desktop in this test");
    let _ = std::fs::remove_dir_all(&dir);
}
