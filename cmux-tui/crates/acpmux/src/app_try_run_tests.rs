use super::*;

#[test]
fn each_typed_request_becomes_one_cmux_try_argv() {
    let argv_of = |run: Value| argv(&run).unwrap();
    assert_eq!(argv_of(json!({"try": "run", "target": "71655"})), ["try", "71655"]);
    assert_eq!(
        argv_of(json!({"try": "run", "target": "https://github.com/manaflow-ai/cmux/pull/71655"})),
        ["try", "https://github.com/manaflow-ai/cmux/pull/71655"]
    );
    assert_eq!(
        argv_of(json!({"try": "run", "target": "#7", "app": "/Applications/cmux DEV x.app"})),
        ["try", "#7", "--app", "/Applications/cmux DEV x.app"]
    );
    assert_eq!(argv_of(json!({"try": "list"})), ["try", "list"]);
    assert_eq!(argv_of(json!({"try": "stop"})), ["try", "stop"]);
    assert_eq!(argv_of(json!({"try": "stop", "which": "all"})), ["try", "stop", "all"]);
    assert_eq!(argv_of(json!({"try": "open", "which": "71655"})), ["try", "open", "71655"]);
    assert_eq!(argv_of(json!({"try": "undo"})), ["try", "undo"]);
    assert_eq!(argv_of(json!({"try": "share", "target": "lane/x"})), ["try", "lane/x", "--share"]);
}

#[test]
fn a_request_never_carries_a_flag_or_a_second_command() {
    for target in
        ["", "--help", "-x", "a b", "a\nb", "71655; rm -rf ~", "../x", "/etc/passwd", "a..b"]
    {
        assert!(argv(&json!({"try": "run", "target": target})).is_err(), "{target:?}");
    }
    for which in ["--all", "a b", "PR-1", "x;y"] {
        assert!(argv(&json!({"try": "stop", "which": which})).is_err(), "{which:?}");
    }
    for app in ["relative.app", "/Applications/cmux", "/a/../b.app", "/x.app\n"] {
        assert!(argv(&json!({"try": "run", "target": "1", "app": app})).is_err(), "{app:?}");
    }
    assert!(argv(&json!({"try": "build"})).is_err());
    assert!(argv(&json!({"customize": "try", "target": "pr:1"})).is_err());
}

#[test]
fn the_person_reads_the_result_and_on_failure_why() {
    assert_eq!(said(true, b"Opened cmux PR #1\n", b"progress"), "Opened cmux PR #1");
    assert_eq!(
        said(false, b"", b"no checkout: set CMUX_APP_TRY_REPO\n"),
        "no checkout: set CMUX_APP_TRY_REPO"
    );
    assert_eq!(said(false, b"plan", b"why"), "plan\nwhy");
    let long = "x".repeat(9000);
    assert_eq!(said(true, long.as_bytes(), b"").chars().count(), 6000);
}

#[test]
fn a_try_waits_for_a_build_and_the_rest_are_quick() {
    assert_eq!(limit_for(&json!({"try": "run", "target": "1"})), TRY_LIMIT);
    assert_eq!(limit_for(&json!({"try": "list"})), QUICK_LIMIT);
}
