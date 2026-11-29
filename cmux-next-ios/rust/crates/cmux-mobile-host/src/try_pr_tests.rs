use super::*;
use std::os::unix::fs::PermissionsExt;

fn script(dir: &Path, body: &str) -> Runner {
    // `fs::write` holds a write fd while it writes; another test thread that forks then
    // passes it to its child until that child execs, and running try.sh fails with
    // ETXTBSY (sh exits 126). A separate `cp` writes the executable, so no fd of this
    // process ever writes the inode that runs (the class: optchat-chief tests/exe/mod.rs).
    let path = dir.join("try.sh");
    let source = dir.join("try.sh.src");
    std::fs::write(&source, format!("#!/bin/sh\n{body}\n")).unwrap();
    let copied = std::process::Command::new("cp").arg(&source).arg(&path).status().unwrap();
    assert!(copied.success(), "cp {} {}: {copied}", source.display(), path.display());
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    Runner { script: path, shell: PathBuf::from("/bin/sh") }
}

#[test]
fn only_the_three_ops_with_a_real_number_pass() {
    assert_eq!(parse(&serde_json::json!({"op": "list"})).unwrap(), Op::List);
    assert_eq!(parse(&serde_json::json!({"op": "status"})).unwrap(), Op::Status);
    assert_eq!(parse(&serde_json::json!({"op": "install", "pr": 48991})).unwrap(), Op::Install(48991));
    assert_eq!(parse(&serde_json::json!({"op": "install", "pr": "48991"})).unwrap(), Op::Install(48991));
    for bad in [
        serde_json::json!({"op": "install"}),
        serde_json::json!({"op": "install", "pr": 0}),
        serde_json::json!({"op": "install", "pr": -3}),
        serde_json::json!({"op": "install", "pr": "+3"}),
        serde_json::json!({"op": "install", "pr": ""}),
        serde_json::json!({"op": "install", "pr": "48991; rm -rf ~"}),
        serde_json::json!({"op": "install", "pr": 1, "device": "x"}),
        serde_json::json!({"op": "list", "pr": 1}),
        serde_json::json!({"op": "run"}),
        serde_json::json!([]),
    ] {
        assert_eq!(parse(&bad).unwrap_err().code, "bad_request", "{bad}");
    }
}

#[test]
fn lines_lose_escapes_and_control_characters() {
    assert_eq!(clean_line("\u{1b}[1;32mok\u{1b}[0m\tdone\r"), "ok done");
    assert_eq!(clean_line(&"x".repeat(1000)).len(), MAX_LINE_CHARS);
}

#[tokio::test]
async fn list_relays_the_scripts_json_even_on_its_error() {
    let dir = tempfile::tempdir().unwrap();
    let runner = script(
        dir.path(),
        r#"[ "$1" = list ] || exit 9
echo 'noise from a profile'
echo '{"schema":"cmux.ios-try.list.v1","error":"gh is not signed in","prs":[]}'
exit 1"#,
    );
    let list = runner.list().await.unwrap();
    assert_eq!(list["error"], "gh is not signed in");
    let broken = script(dir.path(), "echo 'gh: command not found'; exit 127");
    let refusal = broken.list().await.unwrap_err();
    assert_eq!(refusal.code, "unavailable");
    assert!(refusal.reason.contains("gh: command not found"), "{}", refusal.reason);
}

#[tokio::test]
async fn one_install_at_a_time_and_its_lines_and_exit_stay_for_status() {
    let dir = tempfile::tempdir().unwrap();
    let gate = dir.path().join("go");
    let runner = script(
        dir.path(),
        &format!(
            "echo \"installing #$1\"; while [ ! -e '{}' ]; do sleep 0.05; done; echo 'try: installed' >&2; exit 3",
            gate.display()
        ),
    );
    let installs = Installs::new();
    let mut first = installs.start(&runner, 7).unwrap();
    // The same PR joins the running install; another is refused.
    let _joined = installs.start(&runner, 7).unwrap();
    assert_eq!(installs.start(&runner, 8).unwrap_err().code, "busy");
    std::fs::write(&gate, "").unwrap();
    let done = first.wait_for(|run| run.exit.is_some()).await.unwrap().clone();
    assert_eq!(done.exit, Some(3));
    // A login shell's profile may print first; the script's lines come last, stderr too.
    assert!(
        Vec::from(done.lines.clone()).ends_with(&["installing #7".to_owned(), "try: installed".to_owned()])
    );
    assert_eq!(installs.last().unwrap(), done);
    // Done, so the next PR may start.
    let mut next = installs.start(&runner, 8).unwrap();
    assert_eq!(next.borrow_and_update().pr, 8);
}

async fn frames(run: watch::Receiver<Run>) -> Vec<Value> {
    let out = std::sync::Arc::new(Mutex::new(Vec::new()));
    let sink = out.clone();
    stream(run, move |frame| {
        sink.lock().unwrap().push(frame);
        std::future::ready(Ok(()))
    })
    .await
    .unwrap();
    std::mem::take(&mut *out.lock().unwrap())
}

// #51721 F1: a phone that joins mid-run (the relaunched app) gets the lines printed
// before it joined, then the rest, then the end.
#[tokio::test]
async fn a_subscriber_joining_mid_run_gets_every_line_and_the_end() {
    let dir = tempfile::tempdir().unwrap();
    let gate = dir.path().join("go");
    let runner = script(
        dir.path(),
        &format!(
            "echo one; echo two; while [ ! -e '{}' ]; do sleep 0.05; done; echo three; exit 0",
            gate.display()
        ),
    );
    let installs = Installs::new();
    let mut first = installs.start(&runner, 5).unwrap();
    first.wait_for(|run| run.lines.back().is_some_and(|line| line == "two")).await.unwrap();
    let late = installs.start(&runner, 5).unwrap();
    let late = tokio::spawn(frames(late));
    std::fs::write(&gate, "").unwrap();
    let late = late.await.unwrap();
    let lines: Vec<&str> = late.iter().filter_map(|frame| frame["line"].as_str()).collect();
    assert!(lines.ends_with(&["one", "two", "three"]), "{late:?}");
    assert_eq!(late.last().unwrap(), &serde_json::json!({"done": true, "pr": 5, "exit": 0}));
}

// #51721 F1: an install past its bound is stopped and reads exit -2, and the next PR may
// start.
#[tokio::test]
async fn an_install_past_its_bound_ends_with_exit_minus_two() {
    let dir = tempfile::tempdir().unwrap();
    let runner = script(dir.path(), "echo waiting; sleep 30");
    let installs = Installs::with_timeout(Duration::from_millis(500));
    let run = installs.start(&runner, 9).unwrap();
    let end = tokio::time::timeout(Duration::from_secs(10), frames(run)).await.unwrap();
    assert_eq!(end.last().unwrap(), &serde_json::json!({"done": true, "pr": 9, "exit": -2}));
    assert_eq!(installs.last().unwrap().exit, Some(-2));
    assert!(installs.start(&runner, 10).is_ok());
}

// #51721 F2: a script that exits while a child it started still holds stdout ends at its
// own exit (plus the short drain), not at the child's or the 4 h bound.
#[tokio::test]
async fn a_child_holding_stdout_does_not_keep_the_install_running() {
    let dir = tempfile::tempdir().unwrap();
    let runner = script(dir.path(), "echo started; sleep 8 & echo done; exit 4");
    let installs = Installs::new();
    let mut run = installs.start(&runner, 11).unwrap();
    let started = std::time::Instant::now();
    let done = tokio::time::timeout(Duration::from_secs(10), run.wait_for(|run| run.exit.is_some()))
        .await
        .unwrap()
        .unwrap()
        .clone();
    assert_eq!(done.exit, Some(4));
    assert!(started.elapsed() < Duration::from_secs(6), "{:?}", started.elapsed());
    assert!(Vec::from(done.lines).ends_with(&["started".to_owned(), "done".to_owned()]));
}
