use super::*;
use std::collections::VecDeque;
use std::sync::Mutex;

/// A controller that answers from a script, in order per route, and records every call.
#[derive(Default)]
struct Fake {
    submit: Mutex<VecDeque<Answer>>,
    waits: Mutex<VecDeque<Answer>>,
    logs: Mutex<VecDeque<Answer>>,
    calls: Mutex<Vec<String>>,
}

fn ok(body: &str) -> Answer {
    Answer { status: 200, body: body.as_bytes().to_vec() }
}

fn job(state: &str, extra: &str) -> Answer {
    ok(&format!(r#"{{"id":"job-1","state":"{state}"{extra}}}"#))
}

impl Fake {
    fn new(submit: Answer, waits: Vec<Answer>, logs: Vec<Answer>) -> Self {
        Self {
            submit: Mutex::new([submit].into()),
            waits: Mutex::new(waits.into()),
            logs: Mutex::new(logs.into()),
            calls: Mutex::default(),
        }
    }
    fn calls(&self) -> Vec<String> {
        self.calls.lock().unwrap().clone()
    }
}

impl Controller for Fake {
    async fn post(&self, path: &str, body: &Value) -> Result<Answer, String> {
        self.calls.lock().unwrap().push(format!("POST {path} {body}"));
        if path == "/v1/jobs" {
            return self.submit.lock().unwrap().pop_front().ok_or("no submit answer".into());
        }
        Ok(ok("{}"))
    }
    async fn get(&self, path: &str) -> Result<Answer, String> {
        self.calls.lock().unwrap().push(format!("GET {path}"));
        let queue = if path.starts_with("/v1/jobs/log") { &self.logs } else { &self.waits };
        // An empty log answer once the script runs out: no more output yet.
        Ok(queue.lock().unwrap().pop_front().unwrap_or_else(|| {
            if path.starts_with("/v1/jobs/log") {
                ok("")
            } else {
                Answer { status: 599, body: vec![] }
            }
        }))
    }
}

fn source() -> Source {
    Source { repo: "manaflow-ai/cmux".into(), commit: "a".repeat(40), dir: "cmux-tui".into() }
}

async fn go(fake: &Fake) -> (Outcome, Vec<u8>) {
    let mut seen = Vec::new();
    let mut out = |d: &[u8]| seen.extend_from_slice(d);
    let body = submit_body(&source(), "cargo test -p acpmux", 30, "vm_1");
    let outcome = run(fake, &body, 30, &mut out).await;
    (outcome, seen)
}

fn ready_then(rest: &str) -> Answer {
    let mut body = READY.to_vec();
    body.extend_from_slice(rest.as_bytes());
    Answer { status: 200, body }
}

#[test]
fn off_by_default_and_the_variable_decides_over_the_setting() {
    assert!(!on_in(None, None));
    assert!(!on_in(None, Some("")));
    assert!(on_in(None, Some("1")));
    assert!(on_in(None, Some(" ON ")));
    let doc = serde_json::json!({"cloud": {"runVmViaCi": true}});
    assert!(on_in(Some(&doc), None));
    assert!(!on_in(Some(&doc), Some("0")));
    assert!(!on_in(Some(&serde_json::json!({})), None));
}

#[test]
fn start_by_is_clamped_to_the_controllers_range() {
    assert_eq!(start_by_s(None), 30);
    assert_eq!(start_by_s(Some("0")), 1);
    assert_eq!(start_by_s(Some("90")), 90);
    assert_eq!(start_by_s(Some("9999")), 600);
    assert_eq!(start_by_s(Some("x")), 30);
}

#[test]
fn the_controller_comes_from_the_variable_else_the_fleet_clients_file() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("client.json");
    std::fs::write(&file, r#"{"controller":"http://ctl.example:18765/"}"#).unwrap();
    let none = |_: &str| None;
    assert_eq!(controller_url(none, Some(&file)).as_deref(), Some("http://ctl.example:18765"));
    let set = |_: &str| Some("https://other.example".to_owned());
    assert_eq!(controller_url(set, Some(&file)).as_deref(), Some("https://other.example"));
    assert_eq!(controller_url(none, Some(&dir.path().join("missing.json"))), None);
    assert_eq!(controller_url(|_: &str| Some("ftp://x".into()), None), None);
}

#[test]
fn github_remotes_read_as_owner_and_name() {
    assert_eq!(
        github_repo("https://github.com/manaflow-ai/cmux.git").as_deref(),
        Some("manaflow-ai/cmux")
    );
    assert_eq!(github_repo("git@github.com:manaflow-ai/cmux").as_deref(), Some("manaflow-ai/cmux"));
    assert_eq!(github_repo("https://example.com/a/b"), None);
    assert_eq!(github_repo("https://github.com/a/b/c"), None);
}

#[test]
fn the_submit_is_an_interactive_job_with_its_start_by() {
    let body = submit_body(&source(), "cargo test", 45, "vm_1");
    assert_eq!(body["request_class"], "interactive");
    assert_eq!(body["start_by_s"], 45);
    assert_eq!(body["ref"], "a".repeat(40));
    assert_eq!(body["labels"][0], POOL_LABEL);
    let script = body["command"].as_str().unwrap();
    assert!(script.contains("cd 'cmux-tui'"), "{script}");
    assert!(script.contains("exec /bin/sh -c 'cargo test'"), "{script}");
    // The ready line comes after the setup and before the command.
    let ready = script.find("tree ready").unwrap();
    assert!(script.find("git fetch").unwrap() < ready && ready < script.find("exec ").unwrap());
}

#[tokio::test]
async fn a_501_hands_the_command_back_at_once() {
    let fake = Fake::new(
        Answer { status: 501, body: b"request_class interactive is off".to_vec() },
        vec![],
        vec![],
    );
    let (outcome, seen) = go(&fake).await;
    assert!(matches!(&outcome, Outcome::HandBack(why) if why.contains("501")), "{outcome:?}");
    assert!(seen.is_empty());
    assert_eq!(fake.calls().len(), 1, "one submit and nothing else: {:?}", fake.calls());
}

#[tokio::test]
async fn an_unreachable_controller_or_a_refusal_hands_it_back() {
    struct Down;
    impl Controller for Down {
        async fn post(&self, _: &str, _: &Value) -> Result<Answer, String> {
            Err("connection refused".into())
        }
        async fn get(&self, _: &str) -> Result<Answer, String> {
            Err("connection refused".into())
        }
    }
    let mut out = |_: &[u8]| {};
    let body = submit_body(&source(), "cargo build", 30, "vm_1");
    assert!(matches!(run(&Down, &body, 30, &mut out).await, Outcome::HandBack(_)));
    let fake = Fake::new(Answer { status: 400, body: b"start_by_s 0".to_vec() }, vec![], vec![]);
    assert!(matches!(go(&fake).await.0, Outcome::HandBack(why) if why.contains("400")));
}

#[tokio::test]
async fn a_start_by_cancel_hands_it_back_with_the_controllers_reason() {
    let reason = r#","error":"not started by its start_by 2026-11-30T00:00:30Z (30s after submit): no machine in time; run it where it is""#;
    let fake = Fake::new(job("queued", ""), vec![job("cancelled", reason)], vec![]);
    let (outcome, seen) = go(&fake).await;
    match outcome {
        Outcome::HandBack(why) => assert!(why.contains("run it where it is"), "{why}"),
        other => panic!("{other:?}"),
    }
    assert!(seen.is_empty());
}

#[tokio::test]
async fn a_job_whose_tree_could_not_be_set_up_hands_it_back() {
    // Leased, then failed before the ready line: the command never ran there.
    let fake = Fake::new(
        job("queued", ""),
        vec![job("running", ""), job("failed", r#","exit_code":1"#)],
        vec![],
    );
    assert!(matches!(go(&fake).await.0, Outcome::HandBack(_)));
}

#[tokio::test(start_paused = true)]
async fn a_job_still_queued_past_its_start_by_is_cancelled_here_too() {
    struct Slow(Mutex<Vec<String>>);
    impl Controller for Slow {
        async fn post(&self, path: &str, _: &Value) -> Result<Answer, String> {
            self.0.lock().unwrap().push(path.to_owned());
            Ok(job("queued", ""))
        }
        async fn get(&self, path: &str) -> Result<Answer, String> {
            if path.starts_with("/v1/jobs/log") {
                return Ok(ok(""));
            }
            tokio::time::sleep(Duration::from_secs(WAIT_S)).await;
            Ok(job("queued", ""))
        }
    }
    let slow = Slow(Mutex::default());
    let mut out = |_: &[u8]| {};
    let body = submit_body(&source(), "cargo build", 30, "vm_1");
    assert!(
        matches!(run(&slow, &body, 30, &mut out).await, Outcome::HandBack(why) if why.contains("in 30 s"))
    );
    assert!(slow.0.lock().unwrap().iter().any(|p| p.starts_with("/v1/jobs/cancel?id=job-1")));
}

#[tokio::test]
async fn success_streams_the_commands_output_without_the_ready_line_and_takes_its_exit() {
    let fake = Fake::new(
        job("queued", ""),
        vec![job("running", ""), job("done", r#","exit_code":0"#)],
        vec![ok(""), ready_then("Compiling acpmux\n"), ok("test result: ok\n")],
    );
    let (outcome, seen) = go(&fake).await;
    assert_eq!(outcome, Outcome::Ran { exit: 0, job: "job-1".into() });
    assert_eq!(String::from_utf8(seen).unwrap(), "Compiling acpmux\ntest result: ok\n");
    let calls = fake.calls();
    assert!(calls[0].starts_with("POST /v1/jobs {"), "{calls:?}");
    assert!(
        calls.iter().any(|c| c.starts_with("GET /v1/jobs/wait?id=job-1&state=queued")),
        "{calls:?}"
    );
    assert!(!calls.iter().any(|c| c.contains("cancel")), "{calls:?}");
}

#[tokio::test]
async fn a_red_run_there_is_the_commands_red_not_a_hand_back() {
    let fake = Fake::new(
        job("queued", ""),
        vec![job("failed", r#","exit_code":101"#)],
        vec![ready_then("test failed\n")],
    );
    let (outcome, seen) = go(&fake).await;
    assert_eq!(outcome, Outcome::Ran { exit: 101, job: "job-1".into() });
    assert_eq!(seen, b"test failed\n");
}

#[tokio::test]
async fn a_wait_that_breaks_after_the_command_started_is_not_rerun_here() {
    // The wait answers 599 once the script runs out: the command already ran there.
    let fake = Fake::new(job("running", ""), vec![], vec![ready_then("half\n")]);
    assert_eq!(go(&fake).await.0, Outcome::Ran { exit: 255, job: "job-1".into() });
    // And before it started: a hand-back, and the job is cancelled.
    let fake = Fake::new(job("queued", ""), vec![], vec![]);
    assert!(matches!(go(&fake).await.0, Outcome::HandBack(_)));
    assert!(fake.calls().iter().any(|c| c.starts_with("POST /v1/jobs/cancel?id=job-1")));
}

#[test]
fn the_ready_line_split_across_chunks_is_still_found() {
    let mut seen = Vec::new();
    let mut out = |d: &[u8]| seen.extend_from_slice(d);
    let mut log = Log { offset: 0, ready: false, held: Vec::new(), out: &mut out };
    log.take(&READY[..5]);
    log.take(&READY[5..]);
    log.take(b"x\n");
    assert!(log.ready);
    assert_eq!(seen, b"x\n");
}

#[test]
fn the_ci_notes_are_router_notes() {
    assert!(super::super::run_vm::is_note(&format!("{NOTE}handed back: 501")));
}
