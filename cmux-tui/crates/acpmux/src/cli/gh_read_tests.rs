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
    let ctx = LogContext { caller: "session:lane-1\n", id: Some("12.3"), cwd: "/w", session: "s" };
    let poller = json!({"source": "cache", "ageSecs": 7});
    let line = log_line("repos/O/R/pulls/1", &poller, &ctx, 1000.12345, Duration::from_millis(42));
    assert_eq!(line["caller"], "session:lane-1");
    assert_eq!(line["call"], "api repos/O/R/pulls/1");
    assert_eq!(line["method"], "GET");
    assert_eq!(line["charged"], false);
    assert_eq!(line["via"], "acpmux");
    assert_eq!(line["repo"], "o/r");
    assert_eq!(line["id"], "12.3");
    assert_eq!(line["source"], "cache");
    assert_eq!(line["age"], 7);
    assert_eq!(line["ms"], 42);
    assert_eq!(line["at"], 1000.123);
}

#[test]
fn append_log_adds_one_line_each_time_and_drops_it_under_a_held_lock() {
    use std::os::unix::io::AsRawFd as _;
    let dir = tempfile::tempdir().expect("tempdir");
    let file = dir.path().join("calls.jsonl");
    append_log(&file, &json!({"n": 1}));
    append_log(&file, &json!({"n": 2}));
    let text = std::fs::read_to_string(&file).expect("read");
    assert_eq!(text, "{\"n\":1}\n{\"n\":2}\n");
    let lock = std::fs::File::open(dir.path().join("calls.lock")).expect("lock made");
    // SAFETY: a lock on a descriptor the test owns.
    assert_eq!(unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX) }, 0);
    append_log(&file, &json!({"n": 3}));
    assert_eq!(std::fs::read_to_string(&file).expect("read"), text, "held alone: dropped");
}
