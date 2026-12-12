//! Regression tests for safe `__dev-reaper` targeting and CLI subcommand fail-closed handling.

use cmuxd::dev_reaper::{BundleMatcher, ProcessEntry, parse_ps_tables, select_targets};
use std::process::Command;

#[test]
fn dev_reaper_never_targets_external_smoke_runner_mentioning_bundle_in_argv() {
    let bundle = "/Users/cmux/Library/Application Support/cmux/tag-app-cache/cmux-prod-v1/cmux DEV prod-v1.app";
    let matcher = BundleMatcher::new(bundle, Some("com.cmuxterm.app.debug.prod.v1"));

    let processes = vec![
        // External smoke harness whose argv contains the bundle path MUST NOT be signaled!
        ProcessEntry {
            pid: 200,
            ppid: 1,
            exe: "/opt/homebrew/bin/python3".into(),
            command: format!("/opt/homebrew/bin/python3 smoke_verify.py {bundle}"),
        },
        // The reaper itself MUST be spared.
        ProcessEntry {
            pid: 300,
            ppid: 1,
            exe: format!("{bundle}/Contents/Resources/bin/cmuxd"),
            command: format!(
                "{bundle}/Contents/Resources/bin/cmuxd __dev-reaper --bundle {bundle}"
            ),
        },
        // Bundle-owned daemon helper MUST be targeted.
        ProcessEntry {
            pid: 400,
            ppid: 1,
            exe: format!("{bundle}/Contents/Resources/bin/cmuxd"),
            command: format!("{bundle}/Contents/Resources/bin/cmuxd --session cmux-app"),
        },
        // Child shell spawned by the bundle daemon MUST also be targeted.
        ProcessEntry {
            pid: 401,
            ppid: 400,
            exe: "/bin/zsh".into(),
            command: "-zsh".into(),
        },
    ];

    let targets = select_targets(&matcher, 300, &processes);
    let pids: Vec<i32> = targets.iter().map(|p| p.pid).collect();
    assert_eq!(
        pids,
        vec![400, 401],
        "must reap only bundle helpers and their children"
    );
}

#[test]
fn dev_reaper_bails_when_another_app_instance_is_running() {
    let bundle = "/tmp/cmux DEV prod-v1.app";
    let matcher = BundleMatcher::new(bundle, None);
    let processes = vec![
        ProcessEntry {
            pid: 500,
            ppid: 1,
            exe: format!("{bundle}/Contents/MacOS/cmux DEV"),
            command: format!("{bundle}/Contents/MacOS/cmux DEV"),
        },
        ProcessEntry {
            pid: 501,
            ppid: 1,
            exe: format!("{bundle}/Contents/Resources/bin/cmuxd"),
            command: format!("{bundle}/Contents/Resources/bin/cmuxd --session cmux-app"),
        },
    ];
    let targets = select_targets(&matcher, 999, &processes);
    assert!(
        targets.is_empty(),
        "must not reap while another app instance runs"
    );
}

#[test]
fn ps_table_join_parses_paths_with_spaces() {
    let cmds = "  400     1 /tmp/cmux DEV t.app/Contents/Resources/bin/cmuxd --session s\n";
    let exes = "  400 /tmp/cmux DEV t.app/Contents/Resources/bin/cmuxd\n";
    let parsed = parse_ps_tables(cmds, exes);
    assert_eq!(parsed.len(), 1);
    assert_eq!(parsed[0].pid, 400);
    assert_eq!(parsed[0].ppid, 1);
    assert_eq!(
        parsed[0].exe,
        "/tmp/cmux DEV t.app/Contents/Resources/bin/cmuxd"
    );
}

#[test]
fn cli_compat_subcommands_exit_fast_and_unknown_fails_closed() {
    let bin = env!("CARGO_BIN_EXE_cmuxd");

    let dev_list = Command::new(bin)
        .args(["device", "list", "--json"])
        .output()
        .expect("run device list");
    assert!(dev_list.status.success());
    let parsed: serde_json::Value =
        serde_json::from_slice(&dev_list.stdout).expect("valid device list json");
    assert_eq!(parsed["devices"], serde_json::json!([]));
    assert_eq!(parsed["available"], serde_json::json!([]));
    assert_eq!(parsed["invites"], serde_json::json!([]));

    let dev_audit = Command::new(bin)
        .args(["device", "audit", "--json", "--limit", "8"])
        .output()
        .expect("run device audit");
    assert!(dev_audit.status.success());
    let audit_json: serde_json::Value =
        serde_json::from_slice(&dev_audit.stdout).expect("valid device audit json");
    assert_eq!(audit_json["entries"], serde_json::json!([]));

    let adopt = Command::new(bin)
        .args(["__adopt-build-homes"])
        .output()
        .expect("run adopt");
    assert!(adopt.status.success());

    let acp_ls = Command::new(bin)
        .args(["acp", "host", "ls", "--json"])
        .output()
        .expect("run acp host ls");
    assert!(acp_ls.status.success());

    let unknown = Command::new(bin)
        .args(["definitely-unknown-subcommand"])
        .output()
        .expect("run unknown");
    assert!(
        !unknown.status.success(),
        "unknown subcommand must fail closed instead of spawning a daemon"
    );
}
