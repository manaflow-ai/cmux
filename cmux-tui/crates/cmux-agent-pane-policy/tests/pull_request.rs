//! Pins the `pull_request` and `pull_request_view` ops to what Swift `AgentPanePullRequest`
//! (AgentPanePullRequest.swift) answers: the cases of AgentPaneBaseRedsTests.swift, then gh view
//! parse edges from tests/cases/pull_request.json.

use cmux_agent_pane_policy::ffi::{ERR_INVALID, call};
use serde_json::{Value, json};

/// One CheckRun as GraphQL answers it (AgentPaneBaseRedsTests `run`).
fn run(name: &str, conclusion: &str, workflow: i64, run: i64) -> Value {
    run_full(name, conclusion, workflow, run, "COMPLETED", "pull_request")
}

fn run_full(
    name: &str,
    conclusion: &str,
    workflow: i64,
    run: i64,
    status: &str,
    event: &str,
) -> Value {
    json!({"__typename": "CheckRun", "name": name, "status": status, "conclusion": conclusion,
           "checkSuite": {"workflowRun": {"databaseId": run, "event": event,
                                          "workflow": {"databaseId": workflow, "name": format!("w{workflow}")}}}})
}

/// A commit status (AgentPaneBaseRedsTests `status`).
fn status(context: &str, state: &str) -> Value {
    json!({"__typename": "StatusContext", "context": context, "state": state})
}

fn op(kind: &str, rollup: &[Value], base: Option<&[String]>) -> Value {
    let mut request = json!({"kind": kind, "rollup": rollup});
    if let (Some(base), Some(object)) = (base, request.as_object_mut()) {
        object.insert("failingOnBase".into(), json!(base));
    }
    call("pull_request", &request).expect("pull_request answers")
}

fn failing(rollup: &[Value]) -> Vec<String> {
    serde_json::from_value(op("failing", rollup, None)["identities"].clone()).expect("ids")
}

fn identity(check: Value) -> String {
    op("identity", &[check], None)["identities"][0].as_str().expect("id").to_owned()
}

fn counted(rollup: &[Value]) -> Vec<Value> {
    let kept: Vec<usize> =
        serde_json::from_value(op("counted", rollup, None)["kept"].clone()).expect("kept");
    kept.iter().filter_map(|&i| rollup.get(i).cloned()).collect()
}

fn check_list(rollup: &[Value], base: &[String]) -> Vec<Value> {
    op("check_list", rollup, Some(base))["checkList"].as_array().expect("list").clone()
}

fn checks(rollup: &[Value], base: &[String]) -> Value {
    op("checks", rollup, Some(base))["checks"].clone()
}

fn on_base(list: &[Value], name: &str) -> Option<bool> {
    list.iter().find(|c| c["name"] == name).and_then(|c| c["onBase"].as_bool())
}

fn view(object: Value) -> Value {
    call("pull_request_view", &object).expect("view answers")["pullRequest"].clone()
}

fn pr(rollup: Vec<Value>, base: Option<Vec<Value>>) -> Value {
    let mut object =
        json!({"url": "https://github.com/o/r/pull/1", "number": 1, "statusCheckRollup": rollup});
    if let (Some(base), Some(map)) = (base, object.as_object_mut()) {
        map.insert("baseStatusCheckRollup".into(), json!(base));
    }
    view(object)
}

#[test]
fn a_cancelled_run_never_excuses_a_head_red() {
    let base = [
        run("Verify / scripts", "FAILURE", 1, 100),
        run("Verify / ci-status", "CANCELLED", 1, 100),
        run("Verify / scripts", "SUCCESS", 1, 101),
        run("Verify / ci-status", "SUCCESS", 1, 101),
    ];
    assert!(failing(&base).is_empty());
    let list = check_list(&[run("Verify / scripts", "FAILURE", 1, 200)], &failing(&base));
    assert_eq!(list.len(), 1);
    assert_eq!(on_base(&list, "Verify / scripts"), Some(false));
}

#[test]
fn a_check_red_on_the_base_tip_is_not_the_pull_requests_own() {
    let base = [
        run("Verify / scripts", "SUCCESS", 1, 100),
        run("Verify / scripts", "FAILURE", 1, 101),
        run("web / lint", "SUCCESS", 2, 300),
    ];
    assert_eq!(failing(&base), vec![identity(run("Verify / scripts", "FAILURE", 1, 101))]);
    assert_eq!(identity(run("Verify / scripts", "FAILURE", 1, 101)), "1\u{0}Verify / scripts");
    let head = [run("Verify / scripts", "FAILURE", 1, 200), run("web / lint", "FAILURE", 2, 400)];
    let list = check_list(&head, &failing(&base));
    assert_eq!(on_base(&list, "Verify / scripts"), Some(true));
    assert_eq!(on_base(&list, "web / lint"), Some(false));
}

#[test]
fn a_cancelled_newest_run_is_no_evidence_and_statuses_match_by_name() {
    assert!(failing(&[run("a", "SUCCESS", 1, 1), run("a", "CANCELLED", 1, 2)]).is_empty());
    let base = [status("legacy", "FAILURE")];
    assert_eq!(failing(&base), vec!["\u{0}legacy".to_owned()]);
    let list =
        check_list(&[status("legacy", "FAILURE"), status("only here", "ERROR")], &failing(&base));
    assert_eq!(on_base(&list, "legacy"), Some(true));
    assert_eq!(on_base(&list, "only here"), Some(false));
    // In progress on the base is no evidence; a passing head is never marked.
    assert!(failing(&[run_full("a", "", 1, 1, "IN_PROGRESS", "push")]).is_empty());
    let marked = check_list(&[run("a", "SUCCESS", 1, 5)], &["1\u{0}a".to_owned()]);
    assert_eq!(on_base(&marked, "a"), Some(false));
    // latestRuns with no run ids keeps every context.
    let kept = op("latest_runs", &[status("x", "SUCCESS"), status("y", "FAILURE")], None);
    assert_eq!(kept, json!({"kept": [0, 1]}));
}

#[test]
fn checks_count_and_counted_drops_superseded_runs() {
    let head = [run("t", "FAILURE", 1, 200), run("t", "SUCCESS", 1, 201)];
    assert_eq!(
        checks(&head, &[]),
        json!({"state": "failing", "passed": 1, "total": 2, "failingOnBase": 0})
    );
    assert_eq!(
        checks(&counted(&head), &[]),
        json!({"state": "passing", "passed": 1, "total": 1, "failingOnBase": 0})
    );
    // Cancelled with no replacement counts as failed.
    let lone = [run("t", "CANCELLED", 1, 200), run("u", "SUCCESS", 1, 200)];
    let lone_counted = counted(&lone);
    assert_eq!(
        checks(&lone_counted, &[]),
        json!({"state": "failing", "passed": 1, "total": 2, "failingOnBase": 0})
    );
    let states: Vec<Value> =
        check_list(&lone_counted, &[]).iter().map(|c| c["state"].clone()).collect();
    assert_eq!(states, vec![json!("failed"), json!("passed")]);
    // push and pull_request runs of one check each count.
    let events = [
        run_full("t", "FAILURE", 1, 10, "COMPLETED", "push"),
        run_full("t", "SUCCESS", 1, 11, "COMPLETED", "pull_request"),
    ];
    assert_eq!(counted(&events).len(), 2);
    // A same-identity rerun that broke it.
    let broke = counted(&[run("t", "SUCCESS", 1, 1), run("t", "FAILURE", 1, 2)]);
    assert_eq!(
        checks(&broke, &[]),
        json!({"state": "failing", "passed": 0, "total": 1, "failingOnBase": 0})
    );
    // No event: never superseded.
    let no_event = json!({"name": "t", "conclusion": "FAILURE", "status": "COMPLETED",
                          "checkSuite": {"workflowRun": {"databaseId": 1, "workflow": {"databaseId": 1}}}});
    let mut newer = no_event.clone();
    newer["conclusion"] = json!("SUCCESS");
    newer["checkSuite"]["workflowRun"]["databaseId"] = json!(2);
    assert_eq!(
        checks(&counted(&[no_event, newer]), &[]),
        json!({"state": "failing", "passed": 1, "total": 2, "failingOnBase": 0})
    );
    // Skipped never counts.
    assert_eq!(counted(&[run("s", "SKIPPED", 1, 1), status("x", "skipped")]).len(), 0);
}

#[test]
fn another_workflows_same_name_is_not_the_same_check() {
    let base = [run("test", "FAILURE", 2, 300)];
    let head = [run("test", "FAILURE", 1, 200), run("test", "FAILURE", 2, 400)];
    let list = check_list(&head, &failing(&base));
    let marks: Vec<Value> = list.iter().map(|c| c["onBase"].clone()).collect();
    assert_eq!(marks, vec![json!(false), json!(true)]);
    assert_eq!(checks(&head, &failing(&base))["failingOnBase"], 1);
}

#[test]
fn a_view_counts_its_rollup_and_marks_from_its_base() {
    let mut rollup: Vec<Value> =
        (0..4).map(|i| run("Swift tests", "CANCELLED", 1, 100 + i)).collect();
    rollup.push(run("Swift tests", "FAILURE", 1, 110));
    rollup.extend((0..3).map(|i| run(&format!("ok {i}"), "SUCCESS", 2, 50)));
    let answer = pr(rollup, None);
    assert_eq!(
        answer["checks"],
        json!({"state": "failing", "passed": 3, "total": 4, "failingOnBase": 0})
    );
    assert_eq!(answer["checkList"][0]["name"], "Swift tests");
    let batched = pr(
        vec![run("scripts", "FAILURE", 1, 200), run("lint", "FAILURE", 2, 400)],
        Some(vec![run("lint", "FAILURE", 2, 300)]),
    );
    assert_eq!(batched["checks"]["failingOnBase"], 1);
    assert_eq!(batched["checkList"][0]["onBase"], false);
    assert_eq!(batched["checkList"][1]["onBase"], true);
}

#[test]
fn rollup_requests_must_be_well_formed() {
    for request in [
        json!({"kind": "counted"}),
        json!({"kind": "counted", "rollup": [1]}),
        json!({"kind": "nope", "rollup": []}),
        json!({"kind": "checks", "rollup": [], "failingOnBase": [1]}),
        json!({"rollup": []}),
    ] {
        assert_eq!(call("pull_request", &request), Err(ERR_INVALID), "{request}");
    }
    assert_eq!(call("pull_request_view", &json!([])), Err(ERR_INVALID));
}

/// Swift `AgentPanePullRequest(ghView:)` on each case's `view`, as `expect` (null for nil).
#[test]
fn gh_view_corpus() {
    let text = include_str!("cases/pull_request.json");
    let cases: Vec<Value> = serde_json::from_str(text).expect("corpus parses");
    assert!(!cases.is_empty());
    for case in cases {
        let got = view(case["view"].clone());
        let expect = &case["expect"];
        if expect.is_null() {
            assert!(got.is_null(), "{}: {got}", case["name"]);
            continue;
        }
        for (key, want) in expect.as_object().expect("expect object") {
            assert_eq!(&got[key.as_str()], want, "{}: {key}", case["name"]);
        }
    }
}
