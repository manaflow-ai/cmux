//! The C ABI the macOS app calls (src/ffi.rs, include/cmux_daemon_launch.h):
//! every golden vector through `cmux_daemon_launch_call`, a watch scenario
//! through the handle, the line splitter, the login capture, and the codes.

use cmux_daemon_launch_core::ffi::*;
use serde_json::Value;
use std::ffi::CString;

#[path = "golden.rs"]
#[allow(dead_code)]
mod golden;

fn take(slot: &mut CmuxDaemonLaunchBytes) -> Value {
    let bytes =
        std::mem::replace(slot, CmuxDaemonLaunchBytes { ptr: std::ptr::null_mut(), len: 0 });
    let value = if bytes.ptr.is_null() {
        Value::Null
    } else {
        // SAFETY: a reply buffer of `len` bytes from the library.
        serde_json::from_slice(unsafe { std::slice::from_raw_parts(bytes.ptr, bytes.len) })
            .expect("JSON reply")
    };
    // SAFETY: freed once.
    unsafe { cmux_daemon_launch_bytes_free(bytes) };
    value
}

fn call(op: &str, request: &Value) -> Result<Value, i32> {
    let op = CString::new(op).expect("op");
    let body = serde_json::to_vec(request).expect("request");
    let mut out = CmuxDaemonLaunchBytes { ptr: std::ptr::null_mut(), len: 0 };
    // SAFETY: valid pointers for the call.
    let code = unsafe { cmux_daemon_launch_call(op.as_ptr(), body.as_ptr(), body.len(), &mut out) };
    if code == CMUX_DAEMON_LAUNCH_OK { Ok(take(&mut out)) } else { Err(code) }
}

fn cloud_test_home() -> std::path::PathBuf {
    let home = std::env::temp_dir().join(format!(
        "cmux-cloud-launch-{}-{}",
        std::process::id(),
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos()
    ));
    std::fs::create_dir(&home).expect("unique test home");
    home
}

#[test]
fn c_abi_release_launch_keeps_production_sign_in() {
    use serde_json::json;

    let home = cloud_test_home();
    for bundle in ["com.cmuxterm.app", "com.cmuxterm.app.rc"] {
        for op in ["cloud_environment_local", "cloud_environment_launch_read"] {
            for (arguments, environment) in [
                (json!([]), json!({})),
                (json!(["cmux", "--cloud-backend", "staging"]), json!({})),
                (json!(["cmux", "--cloud-backend=preview-17"]), json!({})),
                (json!([]), json!({"CMUX_NEXT_CLOUD_ENV": "dev"})),
                (
                    json!([]),
                    json!({"CMUX_NEXT_CLOUD_BACKEND": "https://cloud-api-staging.cmux.dev"}),
                ),
            ] {
                let request = json!({
                    "bundleId": bundle, "home": home,
                    "arguments": arguments, "environment": environment,
                });
                let reply = call(op, &request).expect("Cloud launch read");
                let selected = &reply["selection"];
                assert_eq!(selected["auth_web_origin"], "https://cmux.com", "{op}: {request}");
                assert_eq!(selected["name"], "prod", "{op}: {request}");
                assert_eq!(
                    selected["stack_project_id"],
                    cmux_cloud_environment::PRODUCTION_STACK_PROJECT
                );
            }
        }
    }
    std::fs::remove_dir_all(home).unwrap();
}

/// A local Cloud read must not require starting the CLI or a network runtime.
#[test]
fn c_abi_cloud_launch_local_preserves_selection_and_fetch_boundary() {
    let home = cloud_test_home();
    let request = |args: Value, environment: Value| {
        serde_json::json!({
            "bundleId": "com.cmuxterm.app.debug.recovery", "home": home,
            "arguments": args, "environment": environment,
        })
    };
    let read = |args, environment| call("cloud_environment_local", &request(args, environment));
    let known = read(serde_json::json!([]), serde_json::json!({})).expect("local FFI read");
    assert_eq!(known["selection"]["name"], "dev");
    assert_eq!(known["selection"]["bundle_id"], "com.cmuxterm.app.debug.recovery");
    assert_eq!(known["selection"]["config_source"], "known_origin_fallback");
    let selected = read(
        serde_json::json!(["app", "--cloud-backend", "staging"]),
        serde_json::json!({"CMUX_NEXT_CLOUD_BACKEND": "prod"}),
    )
    .unwrap();
    assert_eq!(selected["selection"]["name"], "staging");
    assert_ne!(known["selection"]["auth_namespace"], selected["selection"]["auth_namespace"]);
    // An override belongs to this launch; it must not rewrite the persisted pick.
    assert_eq!(read(serde_json::json!([]), serde_json::json!({})).unwrap(), known);
    // A custom backend with no cache still needs the existing bounded CLI fetch.
    assert_eq!(
        read(serde_json::json!(["--cloud-backend=http://127.0.0.1:47653"]), serde_json::json!({}))
            .unwrap(),
        serde_json::json!({"needsFetch": true})
    );
    let invalid = read(
        serde_json::json!(["--cloud-backend=prod", "--cloud-backend=staging"]),
        serde_json::json!({}),
    )
    .unwrap();
    assert!(invalid["error"].as_str().unwrap().contains("duplicate"));
    // Only this test's create_dir-owned tree is removed.
    std::fs::remove_dir_all(home).unwrap();
}

// The app uses the C entry point. A stale or missing op must never be
// mistaken for a successful login comparison by the caller.
#[test]
fn cmux_next_login_handoff_through_the_app_abi() {
    use serde_json::json;

    let op = "outlived_login";
    let cases = golden::cases("handoff.json");
    let mut checked = 0;
    for case in cases.iter().filter(|case| case["op"] == op) {
        assert_eq!(call(op, &case["request"]), Ok(case["expect"].clone()), "{}", case["name"]);
        checked += 1;
    }
    assert!(checked >= 7);
    for bad in [json!(-1), json!(4294967296_u64), json!("100023"), json!(true)] {
        let request = json!({"app": 100838, "owner": bad});
        assert_eq!(call(op, &request), Err(CMUX_DAEMON_LAUNCH_ERR_INVALID));
    }
}

#[test]
fn c_abi_every_vector_through_the_call() {
    for file in golden::OP_FILES {
        for case in golden::cases(file) {
            let op = case["op"].as_str().unwrap_or_default();
            assert_eq!(
                call(op, &case["request"]),
                Ok(case["expect"].clone()),
                "{file} {}",
                case["name"]
            );
        }
    }
}

#[test]
fn c_abi_the_codes() {
    assert_eq!(cmux_daemon_launch_abi_version(), CMUX_DAEMON_LAUNCH_ABI_VERSION);
    assert_eq!(call("nope", &serde_json::json!({})), Err(CMUX_DAEMON_LAUNCH_ERR_UNKNOWN_OP));
    assert_eq!(
        call("version_decision", &serde_json::json!([1])),
        Err(CMUX_DAEMON_LAUNCH_ERR_INVALID)
    );
    let mut out = CmuxDaemonLaunchBytes { ptr: std::ptr::null_mut(), len: 0 };
    // SAFETY: a null op is refused before any read.
    let code = unsafe { cmux_daemon_launch_call(std::ptr::null(), std::ptr::null(), 0, &mut out) };
    assert_eq!(code, CMUX_DAEMON_LAUNCH_ERR_NULL);
    let op = CString::new("reap_grace_probes").expect("op");
    // SAFETY: an empty request is `{}`.
    let code = unsafe { cmux_daemon_launch_call(op.as_ptr(), std::ptr::null(), 0, &mut out) };
    assert_eq!(code, CMUX_DAEMON_LAUNCH_OK);
    assert_eq!(take(&mut out), serde_json::json!([["--help"], ["help", "start"]]));
}

#[test]
fn c_abi_a_watch_scenario_through_the_handle() {
    // SAFETY: an empty policy is the standard one.
    let watch = unsafe { cmux_daemon_launch_watch_new(std::ptr::null(), 0) };
    assert!(!watch.is_null());
    for scenario in golden::cases("watch.json").into_iter().take(1) {
        for step in scenario["steps"].as_array().into_iter().flatten() {
            let op = CString::new(step["op"].as_str().unwrap_or_default()).expect("op");
            let body = serde_json::to_vec(&step["request"]).expect("request");
            let mut out = CmuxDaemonLaunchBytes { ptr: std::ptr::null_mut(), len: 0 };
            // SAFETY: a live handle and valid pointers.
            let code = unsafe {
                cmux_daemon_launch_watch_call(
                    watch,
                    op.as_ptr(),
                    body.as_ptr(),
                    body.len(),
                    &mut out,
                )
            };
            assert_eq!(code, CMUX_DAEMON_LAUNCH_OK);
            assert_eq!(take(&mut out), step["expect"], "{}", step["op"]);
        }
    }
    // SAFETY: freed once.
    unsafe { cmux_daemon_launch_watch_free(watch) };
    let bad = b"{\"sustainedMs\":\"x\"}";
    // SAFETY: readable bytes.
    assert!(unsafe { cmux_daemon_launch_watch_new(bad.as_ptr(), bad.len()) }.is_null());
}

#[test]
fn c_abi_lines_and_the_login_capture() {
    let lines = cmux_daemon_launch_lines_new();
    let mut out = CmuxDaemonLaunchBytes { ptr: std::ptr::null_mut(), len: 0 };
    let bytes = b"a\nb";
    // SAFETY: a live handle and valid pointers.
    assert_eq!(
        unsafe {
            cmux_daemon_launch_lines_push(lines, bytes.as_ptr(), bytes.len(), false, &mut out)
        },
        0
    );
    assert_eq!(take(&mut out), serde_json::json!(["a"]));
    // SAFETY: as above; the finish takes the rest.
    assert_eq!(
        unsafe { cmux_daemon_launch_lines_push(lines, std::ptr::null(), 0, true, &mut out) },
        0
    );
    assert_eq!(take(&mut out), serde_json::json!(["b"]));
    // SAFETY: freed once.
    unsafe { cmux_daemon_launch_lines_free(lines) };

    let output = b"x\n__CMUX_NEXT_LOGIN_ENV__\nPATH=/p\x00";
    // SAFETY: readable bytes, writable out.
    assert_eq!(
        unsafe { cmux_daemon_launch_login_env_accept(0, output.as_ptr(), output.len(), &mut out) },
        0
    );
    assert_eq!(take(&mut out), serde_json::json!({"PATH": "/p"}));
    // SAFETY: as above.
    assert_eq!(
        unsafe { cmux_daemon_launch_login_env_accept(1, output.as_ptr(), output.len(), &mut out) },
        0
    );
    assert_eq!(take(&mut out), Value::Null);
}
