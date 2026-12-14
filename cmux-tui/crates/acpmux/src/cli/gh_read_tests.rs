use super::*;
use serde_json::json;
use std::time::Duration;

#[test]
fn the_repo_of_a_path_is_lowercased_owner_and_name() {
    assert_eq!(repo_of_path("repos/Octo/App/pulls/1").as_deref(), Some("octo/app"));
    assert_eq!(repo_of_path("/repos/o/r/actions/runs?per_page=1").as_deref(), Some("o/r"));
    assert_eq!(repo_of_path("repos/o/r?x=1").as_deref(), Some("o/r"));
    assert_eq!(repo_of_path("https://api.github.com/repos/o/r/issues").as_deref(), Some("o/r"));
    assert_eq!(repo_of_path("user/repos"), None);
    assert_eq!(repo_of_path("repos/o"), None);
}

#[test]
fn a_write_inside_the_window_reads_fresh() {
    let marks = json!({"Octo/App": 1000.0});
    assert!(written_within("repos/octo/app/pulls/1", &marks, 30, 1020.0));
    assert!(!written_within("repos/octo/app/pulls/1", &marks, 30, 1031.0), "past the window");
    assert!(!written_within("repos/octo/other/pulls/1", &marks, 30, 1020.0), "another repo");
    assert!(!written_within("repos/octo/app/pulls/1", &marks, 0, 1000.0), "fresh 0 reads anyway");
}

#[test]
fn a_star_mark_covers_every_repo_and_the_newer_mark_wins() {
    let marks = json!({"*": 1000.0, "o/r": 900.0});
    assert!(written_within("repos/o/r/issues", &marks, 30, 1010.0));
    assert!(written_within("repos/x/y/issues", &marks, 30, 1010.0));
    assert!(!written_within("repos/x/y/issues", &json!({}), 30, 1010.0));
    assert!(!written_within("repos/x/y/issues", &json!({"x/y": "soon"}), 30, 1010.0));
}

#[test]
fn a_missing_or_broken_marks_file_marks_nothing() {
    let dir = tempfile::tempdir().expect("tempdir");
    let file = dir.path().join("written-at.json");
    assert_eq!(read_marks(&file), json!({}));
    std::fs::write(&file, "[1,2]").expect("write");
    assert_eq!(read_marks(&file), json!({}));
    std::fs::write(&file, r#"{"o/r": 5}"#).expect("write");
    assert_eq!(read_marks(&file), json!({"o/r": 5}));
}

#[test]
fn strict_refuses_a_stale_answer_and_an_empty_body() {
    let fetched = json!({"source": "fetched", "ageSecs": 0});
    assert_eq!(not_an_answer(&json!({"a": 1}), &fetched), None);
    assert_eq!(not_an_answer(&json!([]), &fetched), None);
    assert!(not_an_answer(&Value::Null, &fetched).is_some_and(|w| w.contains("no body")));
    let stale =
        json!({"source": "stale", "ageSecs": 40, "note": "this machine's GitHub budget is spent"});
    let why = not_an_answer(&json!({"a": 1}), &stale).unwrap_or_default();
    assert!(why.contains("40s") && why.contains("budget is spent"), "{why}");
}

#[test]
fn the_session_is_the_first_key_set() {
    let env = |k: &str| match k {
        "CLAUDE_SESSION_ID" => Some("s1".to_owned()),
        "CODEX_THREAD_ID" => Some("t1".to_owned()),
        "ACPMUX_SESSION_NAME" => Some(String::new()),
        _ => None,
    };
    assert_eq!(session_of(env), "s1");
    assert_eq!(session_of(|_| None), "");
}

#[test]
fn a_log_line_names_the_caller_and_says_nothing_was_charged() {
    let ctx = LogContext {
        caller: "session:lane-1\n",
        id: Some("12.3"),
        cwd: "/w",
        ..Default::default()
    };
    let poller = json!({"source": "cache", "ageSecs": 7});
    let line = log_line("repos/O/R/pulls/1", &poller, &ctx, 1000.12345, Duration::from_millis(42));
    assert_eq!(line.get("caller"), Some(&json!("session:lane-1")));
    assert_eq!(line.get("call"), Some(&json!("api repos/O/R/pulls/1")));
    assert_eq!(line.get("method"), Some(&json!("GET")));
    assert_eq!(line.get("charged"), Some(&json!(false)));
    assert_eq!(line.get("via"), Some(&json!("acpmux")));
    assert_eq!(line.get("repo"), Some(&json!("o/r")));
    assert_eq!(line.get("id"), Some(&json!("12.3")));
    assert_eq!(line.get("source"), Some(&json!("cache")));
    assert_eq!(line.get("age"), Some(&json!(7)));
    assert_eq!(line.get("ms"), Some(&json!(42)));
    assert_eq!(line.get("at"), Some(&json!(1000.123)));
}

#[test]
fn append_log_adds_one_line_each_time_and_drops_it_under_a_held_lock() {
    let dir = tempfile::tempdir().expect("tempdir");
    let file = dir.path().join("calls.jsonl");
    append_log(&file, &json!({"n": 1}));
    append_log(&file, &json!({"n": 2}));
    let text = std::fs::read_to_string(&file).expect("read");
    assert_eq!(text, "{\"n\":1}\n{\"n\":2}\n");
    let lock = std::fs::File::open(dir.path().join("calls.lock")).expect("lock made");
    let _held =
        cmux_file_lock::FileLock::take(lock, cmux_file_lock::Kind::Exclusive).expect("lock");
    append_log(&file, &json!({"n": 3}));
    assert_eq!(std::fs::read_to_string(&file).expect("read"), text, "held alone: dropped");
}

#[test]
fn a_read_has_a_deadline_shorter_than_any_caller_waits() {
    // the fleet caller waits 10 s; a read past twice that has no reader.
    assert!(READ_DEADLINE >= Duration::from_secs(10));
    assert!(READ_DEADLINE <= Duration::from_secs(30));
}

/// A read stalled on a real child (`sleep 60`, standing in for a daemon that never answers) ends
/// at its deadline with a refusal, and the child it waited on is gone with it. Unix only: it
/// reaps and probes the child's pid with waitpid and kill, which windows-gnu's libc lacks.
#[cfg(unix)]
#[tokio::test]
async fn a_read_stalled_on_a_real_child_ends_at_its_deadline_and_takes_the_child() {
    let mut child = tokio::process::Command::new("sleep")
        .arg("60")
        .kill_on_drop(true)
        .spawn()
        .expect("spawn sleep");
    let pid = i32::try_from(child.id().expect("a running child")).expect("a pid");
    let started = std::time::Instant::now();
    let got: Result<()> = within(Duration::from_millis(300), async move {
        child.wait().await?;
        Ok(())
    })
    .await;
    let took = started.elapsed();
    let err = got.expect_err("a stalled read is no answer");
    assert!(err.to_string().contains("no answer within"), "{err}");
    assert!(took >= Duration::from_millis(300), "ended before its deadline: {took:?}");
    assert!(took < Duration::from_secs(5), "outlived its deadline: {took:?}");
    let gone = std::time::Instant::now() + Duration::from_secs(5);
    let mut alive = true;
    while std::time::Instant::now() < gone {
        let mut status = 0;
        // SAFETY: waitpid on our own child pid with a valid status pointer.
        let reaped = unsafe { libc::waitpid(pid, &raw mut status, libc::WNOHANG) };
        // SAFETY: kill with signal 0 only probes.
        if reaped == pid || unsafe { libc::kill(pid, 0) } != 0 {
            alive = false;
            break;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    assert!(!alive, "the stalled child outlived the read's deadline");
}
