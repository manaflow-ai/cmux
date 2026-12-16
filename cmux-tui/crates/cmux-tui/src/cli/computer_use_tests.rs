use super::*;

fn words(text: &str) -> Vec<String> {
    text.split_whitespace().map(str::to_owned).collect()
}

#[test]
fn the_commands_parse() {
    assert_eq!(parse(&words("tools")).unwrap(), Request::Tools);
    assert_eq!(parse(&words("mcp")).unwrap(), Request::Mcp { primary: false });
    assert_eq!(parse(&words("mcp --primary")).unwrap(), Request::Mcp { primary: true });
    assert!(parse(&words("mcp --stdio")).is_err());
    assert_eq!(parse(&words("machines")).unwrap(), Request::Machines);
    assert_eq!(
        parse(&words("status --machine studio")).unwrap(),
        Request::Call { tool: "status".into(), args: json!({}), machine: Some("studio".into()) }
    );
    let args = vec![
        "call".to_owned(),
        "click".into(),
        "--args".into(),
        r#"{"window_id":"w","x":1}"#.into(),
    ];
    assert_eq!(
        parse(&args).unwrap(),
        Request::Call {
            tool: "click".into(),
            args: json!({"window_id": "w", "x": 1}),
            machine: None
        }
    );
    assert_eq!(
        parse(&words("screenshot --out /tmp/a.png --window w1")).unwrap(),
        Request::Screenshot {
            out: "/tmp/a.png".into(),
            window: Some("w1".into()),
            display: None,
            machine: None
        }
    );
    assert_eq!(
        parse(&words("approvals forget com.apple.Notes")).unwrap(),
        Request::Approvals { action: "forget", app: Some("com.apple.Notes".into()) }
    );
    assert_eq!(
        parse(&words("approvals revoke-sessions")).unwrap(),
        Request::Approvals { action: "revoke_sessions", app: None }
    );
    assert_eq!(parse(&[]).unwrap(), Request::Help);
}

#[test]
fn bad_commands_are_usage_errors() {
    for bad in [
        "call",
        "call run_shell",
        "call click --args [1]",
        "screenshot",
        "screenshot --out",
        "approvals forget",
        "approvals",
        "settings set mode off",
        "status --force",
    ] {
        assert!(parse(&words(bad)).is_err(), "{bad}");
    }
    let machine_in_args =
        vec!["call".to_owned(), "click".into(), "--args".into(), r#"{"machine":"x"}"#.into()];
    assert!(parse(&machine_in_args).is_err());
}

#[test]
fn the_alerts_commands_parse() {
    let list = |machine: Option<&str>| Request::Call {
        tool: "list_alerts".into(),
        args: json!({}),
        machine: machine.map(str::to_owned),
    };
    assert_eq!(parse(&words("alerts")).unwrap(), list(None));
    assert_eq!(parse(&words("alerts --json")).unwrap(), list(None));
    assert_eq!(parse(&words("alerts --json --machine studio")).unwrap(), list(Some("studio")));
    let args: Vec<String> =
        ["alerts", "dismiss", "96", "--button", "Not Now", "--machine", "studio"]
            .iter()
            .map(|w| (*w).to_owned())
            .collect();
    assert_eq!(
        parse(&args).unwrap(),
        Request::Call {
            tool: "dismiss_alert".into(),
            args: json!({"alert_id": "96", "button": "Not Now"}),
            machine: Some("studio".into()),
        }
    );
    // No button named, no alert named, or a flag nobody knows: usage errors.
    assert!(parse(&words("alerts dismiss 96")).is_err());
    assert!(parse(&words("alerts dismiss --button OK")).is_err());
    assert!(parse(&words("alerts dismiss")).is_err());
    assert!(parse(&words("alerts dismiss 96 --button OK --force yes")).is_err());
    assert!(parse(&words("alerts --all")).is_err());
}

#[test]
fn displays_doctor_and_display_screenshots_parse() {
    assert_eq!(
        parse(&words("displays --machine studio")).unwrap(),
        Request::Call {
            tool: "list_displays".into(),
            args: json!({}),
            machine: Some("studio".into())
        }
    );
    assert_eq!(
        parse(&words("screenshot --out /tmp/a.png --display 69733382")).unwrap(),
        Request::Screenshot {
            out: "/tmp/a.png".into(),
            window: None,
            display: Some("69733382".into()),
            machine: None
        }
    );
    assert_eq!(parse(&words("doctor")).unwrap(), Request::Doctor { machine: None, json: false });
    assert_eq!(
        parse(&words("doctor --json --machine studio")).unwrap(),
        Request::Doctor { machine: Some("studio".into()), json: true }
    );
    for bad in ["screenshot --out a --window w --display 1", "doctor --fix", "displays --all"] {
        assert!(parse(&words(bad)).is_err(), "{bad}");
    }
}

mod doctor_checks {
    use super::super::doctor::{
        Endpoint, Marker, Reply, evaluate, evaluate_with, helper, human, read_marker, read_replies,
    };
    use serde_json::json;

    /// Where every build stages the helper (`cmux_signed_bundle::helper_folder`, #50850).
    const STAGED_EXE: &str = "/Users/p/Library/Application Support/cmux-next/helper/com.cmuxterm.app.nightly.screen-sharing/cmux NIGHTLY Helper.app/Contents/MacOS/cmux-screen-sharing";
    /// The per-build layout before the fixed path: an older daemon's copy.
    const LEGACY_EXE: &str = "/Users/p/Library/Application Support/cmux-next/screen-sharing/com.cmuxterm.app.nightly/computer-use/0123456789abcdef/cmux Screen Sharing.app/Contents/MacOS/cmux-screen-sharing";

    fn ready() -> Endpoint {
        Endpoint::State(json!({"state": "ready", "pid": 7}))
    }

    fn healthy_status() -> serde_json::Value {
        json!({
            "platform": {"os": "macos"},
            "permissions": {"accessibility": "granted", "screen_capture": "granted", "input": "granted"},
            "mode": "fullAccess",
            "allow_own_machines": true,
            "screen_locked": false,
            "worker": {"executable": STAGED_EXE, "pid": 9},
        })
    }

    fn one_display() -> Reply {
        Reply::Ok(json!({"displays": [{"id": "1", "main": true, "scale": 2.0,
            "frame": {"x": 0.0, "y": 0.0, "width": 1512.0, "height": 982.0}}]}))
    }

    fn failing(checks: &[super::super::doctor::Check]) -> Vec<&'static str> {
        checks.iter().filter(|c| !c.ok).map(|c| c.name).collect()
    }

    #[test]
    fn doctor_skips_display_request_when_status_already_ends_the_report() {
        for status in [
            Reply::Ok(json!({"mode": "off"})),
            Reply::Ok(json!({"mode": "not_running"})),
            Reply::Off("disabled".into()),
            Reply::Failed {
                code: "computer_use_unavailable".into(),
                message: "worker unavailable".into(),
            },
        ] {
            let mut asked = Vec::new();
            let (actual, displays) = read_replies(|tool| {
                asked.push(tool.to_owned());
                status.clone()
            });
            assert_eq!(actual, status);
            assert_eq!(asked, ["status"]);
            assert!(matches!(&displays, Reply::Failed { code, .. } if code == "not_asked"));
            let checks = evaluate(None, &Endpoint::Skipped, &actual, &displays);
            assert!(!checks.iter().any(|check| check.name == "displays"));
        }
    }

    #[test]
    fn doctor_still_reads_displays_after_healthy_status() {
        let mut asked = Vec::new();
        let (status, displays) = read_replies(|tool| {
            asked.push(tool.to_owned());
            if tool == "status" { Reply::Ok(healthy_status()) } else { one_display() }
        });
        assert_eq!(asked, ["status", "list_displays"]);
        assert_eq!(displays, one_display());
        assert!(failing(&evaluate(None, &ready(), &status, &displays)).is_empty());
    }

    #[test]
    fn a_healthy_machine_passes_every_check() {
        let checks = evaluate(None, &ready(), &Reply::Ok(healthy_status()), &one_display());
        assert!(failing(&checks).is_empty(), "{checks:?}");
        assert!(checks.iter().all(|c| c.fix.is_none()));
        let helper = checks.iter().find(|c| c.name == "helper").unwrap();
        assert!(
            helper.detail.contains("staged")
                && helper.detail.contains("com.cmuxterm.app.nightly.screen-sharing")
        );
        assert!(human(&checks, true).contains("can capture and act"));
    }

    /// The worker runs from `cmux_signed_bundle::helper_folder` (`cmux-next/helper/<id>/`) since
    /// the stagers share one copy; doctor read only the older root and failed every good Mac.
    #[test]
    fn the_shared_helper_folder_is_the_staged_copy() {
        let mut status = healthy_status();
        status["worker"]["executable"] = json!(
            "/Users/p/Library/Application Support/cmux-next/helper/com.cmuxterm.app.nightly.screen-sharing/cmux NIGHTLY Helper.app/Contents/MacOS/cmux-screen-sharing"
        );
        let checks = evaluate(None, &ready(), &Reply::Ok(status.clone()), &one_display());
        assert!(failing(&checks).is_empty(), "{checks:?}");
        let helper = checks.iter().find(|c| c.name == "helper").unwrap();
        assert!(helper.detail.contains("com.cmuxterm.app.nightly.screen-sharing"), "{helper:?}");
        // Run from inside the app instead: not the staged copy.
        status["worker"]["executable"] = json!(
            "/Applications/cmux NIGHTLY.app/Contents/Library/cmux NIGHTLY Helper.app/Contents/MacOS/cmux-screen-sharing"
        );
        let checks = evaluate(None, &ready(), &Reply::Ok(status), &one_display());
        assert_eq!(failing(&checks), vec!["helper"]);
    }

    /// A worker running the copy at the fixed helper path passes, whether the marker was read
    /// and matched or not read at all (another machine); a marker that disagrees fails.
    #[test]
    fn the_fixed_path_copy_passes_and_a_differing_marker_fails() {
        let body = healthy_status();
        let verified = helper(&body, &|exe| {
            assert_eq!(exe, STAGED_EXE);
            Marker::Matches
        });
        assert!(verified.ok && verified.detail.contains("verified copy"), "{verified:?}");
        let path_only = helper(&body, &|_| Marker::Unread);
        assert!(path_only.ok && path_only.detail.contains("digest not checked"), "{path_only:?}");
        for (marker, detail) in [
            (Marker::Missing, "missing"),
            (Marker::Differs, "does not match"),
            (Marker::Unreadable, "could not read"),
        ] {
            let check = helper(&body, &|_| marker);
            assert!(!check.ok && check.detail.contains(detail), "{check:?}");
            assert!(check.detail.contains(".verified"));
            assert!(check.fix.is_some());
        }
        let checks =
            evaluate_with(None, &ready(), &Reply::Ok(body), &one_display(), &|_| Marker::Differs);
        assert_eq!(failing(&checks), ["helper"]);
    }

    /// A stale copy still fails: an older daemon's per-build copy, or the helper run from
    /// inside the app. Neither fix says "Restart cmux.": the daemon outlives the app.
    #[test]
    fn a_stale_or_unstaged_helper_fails_with_a_fix_that_restarts_the_worker() {
        for exe in [
            LEGACY_EXE,
            "/Applications/cmux NIGHTLY.app/Contents/Library/cmux NIGHTLY Helper.app/Contents/MacOS/cmux-screen-sharing",
        ] {
            let mut body = healthy_status();
            body["worker"]["executable"] = json!(exe);
            let check = helper(&body, &|_| Marker::Matches);
            assert!(!check.ok, "{check:?}");
            let fix = check.fix.unwrap();
            assert!(
                fix.contains("Turn Computer Use off and on") && !fix.contains("Restart cmux."),
                "{fix}"
            );
        }
        let mut body = healthy_status();
        body["worker"]["executable"] = json!(LEGACY_EXE);
        assert!(helper(&body, &|_| Marker::Unread).detail.contains("older cmux"));
    }

    /// cmux#65759: under a relocated job HOME the worker reports its resolved path, which need
    /// not contain `Library/Application Support/cmux-next/helper/`; a matching `.verified`
    /// marker beside it still proves the staged copy. Without one it fails and says why.
    #[test]
    fn a_relocated_home_copy_with_a_matching_marker_passes() {
        let mut body = healthy_status();
        body["worker"]["executable"] = json!(
            "/private/var/ci/job-7/support/cmux-next/helper/com.cmuxterm.app.nightly.screen-sharing/cmux NIGHTLY Helper.app/Contents/MacOS/cmux-screen-sharing"
        );
        let check = helper(&body, &|_| Marker::Matches);
        assert!(check.ok, "{check:?}");
        assert!(check.detail.contains(".verified matches"), "{check:?}");
        let check = helper(&body, &|_| Marker::Differs);
        assert!(!check.ok && check.detail.contains("no .verified marker matching"), "{check:?}");
    }

    /// Another platform's worker binary is reported, never judged.
    #[test]
    fn a_non_mac_worker_is_reported_as_is() {
        let mut body = healthy_status();
        body["platform"]["os"] = json!("linux");
        body["worker"]["executable"] = json!("/usr/libexec/cmux/cmux-tui");
        assert!(helper(&body, &|_| Marker::Differs).ok);
    }

    /// The marker read: the folder's `.verified` against the bundle's own digest, as the
    /// stager writes it after the swap (the marker newer than the bundle is the normal case).
    #[test]
    fn read_marker_compares_the_folder_marker_with_the_bundle_digest() {
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("cmux-next/helper/com.cmuxterm.app.nightly.screen-sharing");
        let app = folder.join("cmux NIGHTLY Helper.app");
        for (part, bytes) in [
            ("Contents/MacOS/cmux-screen-sharing", "binary"),
            ("Contents/_CodeSignature/CodeResources", "seal"),
            ("Contents/Info.plist", "plist"),
        ] {
            let path = app.join(part);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, bytes).unwrap();
        }
        let exe = app.join("Contents/MacOS/cmux-screen-sharing");
        let exe = exe.to_str().unwrap();
        assert_eq!(read_marker(exe), Marker::Missing, "no marker yet");
        let parts = cmux_signed_bundle::digest_parts("cmux-screen-sharing");
        let digest = cmux_signed_bundle::digest_of(&app, &parts).unwrap();
        std::fs::write(folder.join(".verified"), format!("{digest}\n")).unwrap();
        assert_eq!(read_marker(exe), Marker::Matches);
        std::fs::write(app.join("Contents/MacOS/cmux-screen-sharing"), "other").unwrap();
        assert_eq!(read_marker(exe), Marker::Differs);

        // A removed bundle component makes the local digest unreadable.
        // It is a failure, never equivalent to a deliberately skipped read.
        std::fs::remove_file(app.join("Contents/_CodeSignature/CodeResources")).unwrap();
        assert_eq!(read_marker(exe), Marker::Unreadable);
        std::fs::remove_file(folder.join(".verified")).unwrap();
        std::fs::create_dir(folder.join(".verified")).unwrap();
        assert_eq!(read_marker(exe), Marker::Unreadable);
        assert_eq!(read_marker("/usr/bin/cmux-screen-sharing"), Marker::Unreadable);
    }

    #[test]
    fn each_failure_names_its_fix() {
        let mut status = healthy_status();
        status["permissions"]["screen_capture"] = json!("denied");
        status["permissions"]["input"] = json!("unknown");
        status["screen_locked"] = json!(true);
        status["mode"] = json!("lookOnly");
        status["worker"]["executable"] =
            json!("/Applications/cmux NIGHTLY.app/Contents/Helpers/cmux-screen-sharing");
        let checks =
            evaluate(None, &ready(), &Reply::Ok(status), &Reply::Ok(json!({"displays": []})));
        assert_eq!(
            failing(&checks),
            ["helper", "screen_capture", "input", "screen_locked", "mode", "displays"]
        );
        for c in checks.iter().filter(|c| !c.ok) {
            assert!(c.fix.as_deref().is_some_and(|f| !f.is_empty()), "{c:?}");
        }
        assert!(human(&checks, false).contains("fix: "));
    }

    #[test]
    fn an_unreachable_daemon_or_missing_helper_stops_early() {
        let not_asked =
            Reply::Failed { code: "daemon_unreachable".into(), message: "not asked".into() };
        let checks =
            evaluate(None, &Endpoint::Unreachable("no socket".into()), &not_asked, &not_asked);
        assert_eq!(failing(&checks)[0], "daemon");

        let no_helper = "This cmux build can't run Computer Use. Install the latest cmux.";
        let endpoint = Endpoint::State(json!({"state": "unavailable", "reason": no_helper}));
        let failed =
            Reply::Failed { code: "computer_use_unavailable".into(), message: no_helper.into() };
        let checks = evaluate(None, &endpoint, &failed, &failed);
        let worker = checks.iter().find(|c| c.name == "worker").unwrap();
        assert_eq!(worker.fix.as_deref(), Some(no_helper));
    }

    #[test]
    fn a_worker_that_finishes_starting_during_doctor_passes() {
        let endpoint = Endpoint::State(json!({"state": "starting"}));
        let checks = evaluate(None, &endpoint, &Reply::Ok(healthy_status()), &one_display());
        assert!(failing(&checks).is_empty(), "{checks:?}");

        // A later grant failure still fails the report even though the worker answered.
        let mut status = healthy_status();
        status["permissions"]["accessibility"] = json!("denied");
        let checks = evaluate(None, &endpoint, &Reply::Ok(status), &one_display());
        assert_eq!(failing(&checks), ["accessibility"]);

        let unavailable = Reply::Failed {
            code: "computer_use_unavailable".into(),
            message: "worker still starting".into(),
        };
        let checks = evaluate(None, &endpoint, &unavailable, &unavailable);
        assert_eq!(failing(&checks), ["worker", "status"]);
    }

    #[test]
    fn a_daemon_that_disappears_during_doctor_reports_the_actual_failure() {
        let status = Reply::Ok(json!({
            "mode": "not_running",
            "reason": "no daemon socket",
        }));
        let unavailable =
            Reply::Failed { code: "daemon_not_running".into(), message: "no daemon socket".into() };
        let checks = evaluate(None, &ready(), &status, &unavailable);
        assert_eq!(failing(&checks), ["status"]);
        let check = checks.iter().find(|c| c.name == "status").unwrap();
        assert!(check.detail.contains("no daemon socket"));
        assert!(check.fix.as_deref().is_some_and(|fix| fix.contains("Open cmux")));
        assert!(!checks.iter().any(|c| c.name == "helper" || c.name == "screen_locked"));

        let checks = evaluate(Some("fixture"), &Endpoint::Skipped, &status, &unavailable);
        assert_eq!(failing(&checks), ["status"]);
        assert!(checks[0].detail.contains("fixture"));
    }

    #[test]
    fn off_and_other_machines() {
        let checks = evaluate(
            None,
            &ready(),
            &Reply::Ok(json!({"mode": "off", "reason": "set by the person"})),
            &Reply::Off(String::new()),
        );
        assert_eq!(failing(&checks), ["mode"]);

        let mut status = healthy_status();
        status["allow_own_machines"] = json!(false);
        status["platform"]["os"] = json!("linux");
        status["permissions"] = json!({"accessibility": "granted", "screen_capture": "not_needed", "input": "not_needed"});
        status["worker"]["executable"] = json!("/usr/bin/cmux");
        let checks = evaluate(Some("box"), &Endpoint::Skipped, &Reply::Ok(status), &one_display());
        assert_eq!(failing(&checks), ["own_machines"]);
    }
}

#[test]
fn record_parses_its_three_forms() {
    use record::RecordRequest;
    assert_eq!(
        parse(&words("record --out /tmp/a.mp4 --seconds 2.5 --display 3 --machine studio"))
            .unwrap(),
        Request::Record(RecordRequest::Whole {
            out: "/tmp/a.mp4".into(),
            seconds: 2.5,
            options: json!({"display": "3"}),
            machine: Some("studio".into()),
        })
    );
    assert_eq!(
        parse(&words("record start --max-seconds 60 --fps 15 --max-edge 1280")).unwrap(),
        Request::Record(RecordRequest::Start {
            options: json!({"max_seconds": 60.0, "fps": 15, "max_edge": 1280}),
            machine: None,
        })
    );
    assert_eq!(
        parse(&words("record stop --out a.mp4 --id rec-1")).unwrap(),
        Request::Record(RecordRequest::Stop {
            out: "a.mp4".into(),
            id: Some("rec-1".into()),
            machine: None,
        })
    );
    for bad in [
        "record",
        "record --out a.mp4",
        "record --seconds 2",
        "record --out a.mp4 --seconds 0",
        "record --out a.mp4 --seconds soon",
        "record --out a.mp4 --seconds 2 --window w1",
        "record --out a.mp4 --seconds 2 --fps fast",
        "record start --out a.mp4",
        "record start --seconds 2",
        "record stop",
        "record stop --out a.mp4 --seconds 2",
    ] {
        assert!(parse(&words(bad)).is_err(), "{bad}");
    }
    // Every flag the CLI sends is one the tool takes.
    let tool = tools::find("record").unwrap().schema();
    for key in
        ["action", "seconds", "max_seconds", "display", "fps", "max_edge", "recording_id", "offset"]
    {
        assert!(tool["properties"].get(key).is_some(), "{key}");
    }
}

/// What `cmux ARGS` asks the computer-use command for, globals applied.
fn request(text: &str) -> Request {
    let (global, rest) = split(&words(text)).expect("a computer-use command");
    parse(&rest).unwrap().on_machine(global.machine.as_deref())
}

#[test]
fn machine_after_the_command_reaches_the_command() {
    // The global option used to swallow these, so the call ran on this machine.
    assert_eq!(
        request("computer-use status --machine cmux16"),
        Request::Call { tool: "status".into(), args: json!({}), machine: Some("cmux16".into()) }
    );
    assert_eq!(
        request("computer-use call list_windows --machine air-blue"),
        Request::Call {
            tool: "list_windows".into(),
            args: json!({}),
            machine: Some("air-blue".into())
        }
    );
    assert_eq!(
        request("computer-use screenshot --out /tmp/a.png --machine=studio"),
        Request::Screenshot {
            out: "/tmp/a.png".into(),
            window: None,
            display: None,
            machine: Some("studio".into())
        }
    );
}

#[test]
fn machine_before_the_command_is_the_fallback() {
    assert_eq!(
        request("--machine studio computer-use status"),
        Request::Call { tool: "status".into(), args: json!({}), machine: Some("studio".into()) }
    );
    assert_eq!(
        request("--machine studio computer-use status --machine other"),
        Request::Call { tool: "status".into(), args: json!({}), machine: Some("other".into()) }
    );
    assert_eq!(
        request("computer-use status"),
        Request::Call { tool: "status".into(), args: json!({}), machine: None }
    );
    assert!(split(&words("workspace list --machine m")).is_none());
}

/// `cmux --machine studio computer-use upgrade` swapped this Mac's helper and left studio's:
/// the upgrade is local only, so a named machine is refused before anything changes.
#[test]
fn upgrade_on_a_named_machine_is_refused_before_anything_changes() {
    for text in
        ["--machine studio computer-use upgrade", "--machine studio computer-use upgrade --undo"]
    {
        let (global, rest) = split(&words(text)).expect("a computer-use command");
        assert_eq!(global.machine.as_deref(), Some("studio"), "{text}");
        assert_eq!(run(&global, &rest), 2, "{text}");
    }
    assert!(parse(&words("upgrade --machine studio")[..]).is_err());
}

#[test]
fn the_cli_session_key_is_cli_or_its_named_one() {
    assert_eq!(session_key(None), "cli");
    assert_eq!(session_key(Some("  ")), "cli");
    assert_eq!(session_key(Some(" fleet-a ")), "cli:fleet-a");
    assert_eq!(session_key(Some("a\u{7}b")), "cli:ab");
    assert_eq!(session_key(Some(&"x".repeat(200))), format!("cli:{}", "x".repeat(64)));
}

#[test]
fn display_body_prints_ui_tree_outline_in_human_mode_and_keeps_full_json() {
    let body = json!({
        "window_id": "62",
        "truncated": false,
        "root": {"id": "1", "role": "window", "children": [{"id": "2", "role": "button", "name": "7"}]},
        "tree": "[1] window \"Calculator\"\n  [2] button \"7\""
    });
    assert_eq!(
        display_body(body.clone(), super::super::OutputMode::Human),
        json!("[1] window \"Calculator\"\n  [2] button \"7\"")
    );
    assert_eq!(display_body(body.clone(), super::super::OutputMode::Json), body);
    // An empty tree falls back to the structured body rather than printing blank output.
    let empty_tree = json!({"window_id": "62", "truncated": false, "tree": ""});
    assert_eq!(display_body(empty_tree.clone(), super::super::OutputMode::Human), empty_tree);
}
