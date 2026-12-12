//! `cmux chat send SESSION --wait` to a chat on a Cloud VM: the send's own exec waits for the turn it started, and
//! no read answers the turn before the send. A child of `tests`, so its fakes and helpers are in scope.

use super::*;
use crate::cli::cloud_start_chat::wait_script::SENT_START_SECONDS;

/// `cmux chat send` to `sess-1` on `vm-1`, as `send_existing` asks it.
fn existing(wait: bool) -> Request {
    Request {
        prompt: Some("And 2+3?".into()),
        agent: String::new(),
        model: None,
        effort: None,
        mode: None,
        cwd: None,
        from_folder: None,
        environment: None,
        provider: None,
        size: None,
        snapshot: None,
        team: None,
        account: None,
        connection: None,
        machine: Machine::Target("vm-1".into()),
        wait,
        timeout: Duration::from_secs(60),
        make_room: false,
        topic: None,
        bounded: false,
        until: None,
        allow_large: false,
        timings: false,
        no_focus: false,
        repo: None,
        chat_name: None,
    }
}

/// The send's part of its exec: the turn before it (seq 3) and the send.
const SENT: &str = "@@before\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n\
                    @@send\nd-2\n@@exit 0\n@@cwd\n\n";
/// A wait whose `acp wait --until running` resolved: the machine's CLI serves it.
const STARTED: &str = "@@startedexit 0\n@@started\nsess-1                   running\n";
/// The sent turn's end and its reply.
const ENDED: &str = "@@wait 0\n@@history\n{\"turns\":[{\"seq\":4,\"status\":\"completed\",\"endedAt\":12}]}\n\
                     @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"5\"]}\n@@lastexit 0\n";
/// Still the turn before the send, and its reply.
const BEFORE: &str = "@@wait 0\n@@history\n{\"turns\":[{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}]}\n\
                      @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"old\"]}\n@@lastexit 0\n";

fn script(ran: &[String]) -> &str {
    &ran[5]
}

#[test]
fn a_send_that_waits_answers_its_turn_from_the_send_s_own_exec() {
    let mut fake = Fake::new(vec![exec_out(&format!("{SENT}{STARTED}{ENDED}"))]);
    let Outcome::Done(answer) = send_to(&mut fake, &existing(true), "vm-1", "sess-1") else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "5");
    assert_eq!(answer["wait_route"], "send");
    // One Cloud round trip, no pause.
    assert_eq!(fake.ran.len(), 1, "{:?}", fake.ran);
    assert_eq!(fake.paused, Duration::ZERO);
    let sent = script(&fake.ran[0]);
    // The exec's slice starts at its first command; the baseline is read before the send, the folder after it (off
    // the prompt's way), then the wait in what is left of the slice: first for the sent turn to start, then for
    // its end.
    assert!(sent.starts_with("e=$(( $(date +%s) + 20 )); "), "{sent}");
    let at = |needle: &str| sent.find(needle).unwrap_or_else(|| panic!("{needle} in {sent}"));
    assert!(at("echo @@before") < at("acp send --no-wait sess-1 -"));
    assert!(at("acp send --no-wait sess-1 -") < at("acp ls --live"));
    assert!(at("acp ls --live") < at("acp wait sess-1 --timeout \"$f\" --until running"));
    assert!(at("--until running") < at("acp wait sess-1 --timeout \"$s\" >/dev/null"));
    assert!(
        sent.contains("if [ \"$x\" = 0 ] && [ \"$s\" -ge 1 ]; then"),
        "no wait after a refused send or with no time left: {sent}"
    );
}

/// Runs a send's exec `script` in `sh` against a stand-in machine: its `date` reads a clock that only the stand-in
/// `cmux-tui`'s `acp send` moves, by `send_cost` seconds. Answers the stand-in's log of its calls and the stdout.
#[cfg(unix)]
fn run_send_exec(script: &str, send_cost: u64) -> (String, String) {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().display().to_string();
    let bin = dir.path().join("bin");
    let guest_bin = dir.path().join("home/.cmux/bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(&guest_bin).unwrap();
    std::fs::write(dir.path().join("clock"), "1000\n").unwrap();
    let cmux_tui = format!(
        "#!/bin/sh\n\
         echo \"$*\" >> '{root}/log'\n\
         case \"$2\" in\n\
         send) cat >/dev/null; echo $(( $(cat '{root}/clock') + {send_cost} )) > '{root}/clock'; echo d-2 ;;\n\
         history) echo '{{\"turns\":[{{\"seq\":4,\"status\":\"completed\",\"endedAt\":12}}]}}' ;;\n\
         wait) case \"$*\" in *--until*) echo 'sess-1 running' ;; esac ;;\n\
         last) echo '{{\"sessionId\":\"sess-1\",\"replies\":[\"5\"]}}' ;;\n\
         ls) echo '[]' ;;\n\
         esac\n"
    );
    let tools = [
        (guest_bin.join("cmux-tui"), cmux_tui),
        (bin.join("date"), format!("#!/bin/sh\ncat '{root}/clock'\n")),
        (bin.join("timeout"), "#!/bin/sh\nshift\nexec \"$@\"\n".to_owned()),
    ];
    for (path, body) in tools {
        std::fs::write(&path, body).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap_or_default());
    let ran = cmux_process::Command::new("sh")
        .arg("-c")
        .arg(script)
        .env("HOME", dir.path().join("home"))
        .env("PATH", path)
        .output()
        .unwrap();
    let log = std::fs::read_to_string(dir.path().join("log")).unwrap_or_default();
    let stderr = String::from_utf8_lossy(&ran.stderr);
    (log, format!("{}\n@@stderr\n{stderr}", String::from_utf8_lossy(&ran.stdout)))
}

/// The send's exec is bounded from its first command: a slow send leaves the wait only what is left of the slice,
/// and a send that spent it all runs no wait in that exec, so the exec ends inside the Cloud's 25 s limit instead of
/// being killed after the prompt was delivered.
#[cfg(unix)]
#[test]
fn a_slow_send_leaves_its_exec_s_wait_only_what_is_left_of_the_slice() {
    let mut fake = Fake::new(vec![exec_out(&format!("{SENT}{STARTED}{ENDED}"))]);
    let Outcome::Done(_) = send_to(&mut fake, &existing(true), "vm-1", "sess-1") else {
        panic!("{:?}", fake.ran)
    };
    let sent = script(&fake.ran[0]).to_owned();

    let (log, stdout) = run_send_exec(&sent, 4);
    // Its start wait is bounded ([`SENT_START_SECONDS`]), its end wait gets the rest.
    assert!(log.contains("acp wait sess-1 --timeout 3 --until running"), "{log}{stdout}");
    assert!(log.contains("acp wait sess-1 --timeout 16\n"), "{log}");
    assert!(stdout.contains("@@wait 0"), "{stdout}");

    let (log, stdout) = run_send_exec(&sent, 25);
    assert!(log.contains("acp send --no-wait sess-1 -"), "{log}");
    assert!(!log.contains("acp wait"), "no wait once the slice is spent: {log}");
    assert!(stdout.contains("@@exit 0") && !stdout.contains("@@wait"), "{stdout}");
}

/// Runs a send's exec `script` in `sh` against a stand-in machine whose sent turn is refused before its agent starts
/// (`turn_error` -32000, then a failed `turn_result`, as `fail_unstarted_turn` records them): its history shows the
/// failed turn from its `failed_from`th read on (the first is the one before the send), and its
/// `acp wait --until running` blocks its whole `--timeout`, as the machine's does for a chat that reads
/// `disconnected` with no turn. Answers the stdout and the wall time.
#[cfg(unix)]
fn run_refused_send_exec(script: &str, failed_from: u32) -> (String, Duration) {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().display().to_string();
    let bin = dir.path().join("bin");
    let guest_bin = dir.path().join("home/.cmux/bin");
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::create_dir_all(&guest_bin).unwrap();
    std::fs::write(dir.path().join("reads"), "0\n").unwrap();
    let cmux_tui = format!(
        "#!/bin/sh\n\
         case \"$2\" in\n\
         send) cat >/dev/null; echo d-2 ;;\n\
         history) n=$(( $(cat '{root}/reads') + 1 )); echo $n > '{root}/reads'\n\
           if [ $n -ge {failed_from} ]; then\n\
             echo '{{\"turns\":[{{\"seq\":5,\"status\":\"failed\",\"endedAt\":12,\"errorText\":\"the agent could not start: its sandbox refused the folder (-32000)\"}}]}}'\n\
           else echo '{{\"turns\":[{{\"seq\":3,\"status\":\"completed\",\"endedAt\":9}}]}}'; fi ;;\n\
         wait) case \"$*\" in *--until*) sleep \"$5\"; exit 3 ;; esac ;;\n\
         last) echo '{{\"sessionId\":\"sess-1\",\"replies\":[\"old\"]}}' ;;\n\
         ls) echo '[]' ;;\n\
         esac\n"
    );
    let tools = [
        (guest_bin.join("cmux-tui"), cmux_tui),
        (bin.join("timeout"), "#!/bin/sh\nshift\nexec \"$@\"\n".to_owned()),
    ];
    for (path, body) in tools {
        std::fs::write(&path, body).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap_or_default());
    let began = std::time::Instant::now();
    let ran = cmux_process::Command::new("sh")
        .arg("-c")
        .arg(script)
        .env("HOME", dir.path().join("home"))
        .env("PATH", path)
        .output()
        .unwrap();
    (String::from_utf8_lossy(&ran.stdout).into_owned(), began.elapsed())
}

/// A turn refused before its agent starts (2026-12-04: a chat just moved to Cloud whose keeper refused its
/// sandbox) ends 0 to 0.1 s after the send, before the send's own start wait subscribes, and that wait blocked its
/// whole slice (23.4 s) on a turn that had already failed. The send's exec now answers the failure at once when its
/// history read shows it, and within [`SENT_START_SECONDS`] when it fails between that read and the wait; either
/// way `cmux chat send --wait` ends with the turn's own error and exit 1.
#[cfg(unix)]
#[test]
fn a_turn_refused_before_its_agent_starts_ends_the_send_s_wait_with_its_error() {
    let mut fake = Fake::new(vec![exec_out(&format!("{SENT}{STARTED}{ENDED}"))]);
    let Outcome::Done(_) = send_to(&mut fake, &existing(true), "vm-1", "sess-1") else {
        panic!("{:?}", fake.ran)
    };
    let sent = script(&fake.ran[0]).to_owned();
    // Read 1 is before the send, 2 the start wait's history check, 3 the end wait's `@@history`.
    let bounded = [(2, Duration::from_secs(2)), (3, Duration::from_secs(SENT_START_SECONDS + 2))];
    for (failed_from, bound) in bounded {
        let (stdout, took) = run_refused_send_exec(&sent, failed_from);
        assert!(took < bound, "failed from read {failed_from}: answered in {took:?}: {stdout}");
        let mut fake = Fake::new(vec![exec_out(&stdout)]);
        let Outcome::Failed { error, exit } = send_to(&mut fake, &existing(true), "vm-1", "sess-1")
        else {
            panic!("failed from read {failed_from}: {stdout}")
        };
        assert_eq!(exit, 1, "{error}");
        assert_eq!(error["code"], "chat.turn_failed", "{error}");
        let message = error["message"].as_str().unwrap_or_default();
        assert!(message.contains("(-32000)"), "the turn's own error: {error}");
        assert_eq!(fake.ran.len(), 1, "one Cloud round trip: {:?}", fake.ran);
    }
}

/// A send's exec that skipped its wait (no time left of its slice) answers no wait sections: the turn is read by the
/// later waits, and the prompt is sent once.
#[test]
fn a_send_whose_exec_skipped_its_wait_reads_the_turn_after_it() {
    let mut fake = Fake::new(vec![exec_out(SENT), exec_out(&format!("{STARTED}{ENDED}"))]);
    let Outcome::Done(answer) = send_to(&mut fake, &existing(true), "vm-1", "sess-1") else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "5", "{answer}");
    assert!(answer.get("wait_route").is_none(), "{answer}");
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
    let next = script(&fake.ran[1]);
    assert!(next.contains("--until running"), "{next}");
    assert!(!next.contains("acp send"), "the prompt is sent once");
}

/// The race of a plain `acp wait` right after a `--no-wait` send: it resolves on `ready` before the sent turn
/// starts. A read that shows only the turn before the send never answers that turn's reply; with a machine that
/// blocked on `--until running`, the next read is asked at once, never after a fixed pause.
#[test]
fn the_turn_before_the_send_is_never_its_answer() {
    let mut fake = Fake::new(vec![
        exec_out(&format!("{SENT}@@startedexit 3\n@@started\n\n{BEFORE}")),
        exec_out(&format!("{STARTED}{ENDED}")),
    ]);
    let Outcome::Done(answer) = send_to(&mut fake, &existing(true), "vm-1", "sess-1") else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "5", "{answer}");
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
    assert_eq!(fake.paused, Duration::ZERO);
    // The sent turn not seen yet: the next read waits for it to start again.
    assert!(script(&fake.ran[1]).contains("acp wait sess-1 --timeout 20 --until running"));
    assert!(!script(&fake.ran[1]).contains("acp send"), "the prompt is sent once");
}

/// A machine's older CLI refuses `--until running` (a usage error: exit 2, nothing printed), so its wait returned
/// on `ready` at once: the next read comes after the pause, as before.
#[test]
fn a_machine_cli_without_until_running_reads_again_after_a_pause() {
    let mut fake = Fake::new(vec![
        exec_out(&format!("{SENT}@@startedexit 2\n@@started\n\n{BEFORE}")),
        exec_out(&format!("@@startedexit 2\n@@started\n\n{ENDED}")),
    ]);
    let Outcome::Done(answer) = send_to(&mut fake, &existing(true), "vm-1", "sess-1") else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "5");
    assert_eq!(fake.ran.len(), 2, "{:?}", fake.ran);
    assert_eq!(fake.paused, NOT_STARTED_PAUSE);
}

/// Once a read showed the sent turn running, the next waits for its end only: `--until running` would block on a
/// turn that ended between the two reads.
#[test]
fn once_the_sent_turn_is_seen_the_next_read_waits_for_its_end_only() {
    let running = "@@wait 3\n@@history\n{\"turns\":[{\"seq\":4,\"status\":\"running\"}]}\n";
    let mut fake = Fake::new(vec![exec_out(&format!("{SENT}{STARTED}{running}")), exec_out(ENDED)]);
    let Outcome::Done(answer) = send_to(&mut fake, &existing(true), "vm-1", "sess-1") else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "5");
    assert_eq!(fake.paused, Duration::ZERO);
    let next = script(&fake.ran[1]);
    assert!(!next.contains("--until running"), "{next}");
    assert!(next.contains("acp wait sess-1 --timeout 20 >/dev/null"), "{next}");
}

/// A send that does not wait runs no wait on the machine, and its baseline is the plain `@@history`.
#[test]
fn a_send_without_wait_runs_no_wait() {
    let mut fake = Fake::new(vec![exec_out("@@history\n{\"turns\":[]}\n@@send\nd-2\n@@exit 0\n")]);
    let Outcome::Done(answer) = send_to(&mut fake, &existing(false), "vm-1", "sess-1") else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["sent"], true);
    let sent = script(&fake.ran[0]);
    assert!(!sent.contains("acp wait"), "{sent}");
    assert!(sent.contains("echo @@history;"), "{sent}");
}

/// A chat that `start-chat` just created has no earlier turn, so its first send skips the otherwise-required
/// history round trip. The existing-chat path above still reads it.
#[test]
fn a_fresh_chat_send_does_not_read_an_empty_history() {
    let mut fake = Fake::new(vec![exec_out("@@send\nd-1\n@@exit 0\n@@cwd\n\n")]);
    let mut progress = Progress::default();
    let Outcome::Done(answer) = send_prompt(
        &mut fake,
        &existing(false),
        "vm-1",
        "sess-1",
        ("hello", json!({"machine_id": "vm-1"}), None, false),
        Deadline(None),
        &mut progress,
    ) else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["sent"], true);
    let sent = script(&fake.ran[0]);
    assert!(!sent.contains("acp history"), "{sent}");
    assert!(sent.contains("acp send --no-wait sess-1 -"), "{sent}");
}

#[test]
fn a_wait_for_the_start_is_known_by_what_it_printed_or_its_timeout() {
    let polled = |text: &str| sections(text);
    assert!(waited_for_start(&polled("@@startedexit 0\n@@started\nsess-1 running\n")));
    assert!(waited_for_start(&polled(
        "@@startedexit 2\n@@started\nsess-1 waiting for permission (1)\n"
    )));
    assert!(waited_for_start(&polled("@@startedexit 3\n@@started\n\n")));
    assert!(
        !waited_for_start(&polled("@@startedexit 2\n@@started\n\n")),
        "an older CLI's usage error"
    );
    assert!(!waited_for_start(&polled("@@wait 0\n")), "a read without the step");
}

/// Runs a wait read's `script` in `sh` against a stand-in machine whose newest turn is `newest` (none: no turn yet)
/// and whose `acp wait --until running` blocks `start_wait_s` seconds before it times out (exit 3), as the
/// machine's does when no turn starts. Answers the stand-in's log of its calls, the stdout and the wall time.
#[cfg(unix)]
fn run_wait_read(
    script: &str,
    newest: Option<u64>,
    start_wait_s: u64,
) -> (String, String, Duration) {
    use std::os::unix::fs::PermissionsExt as _;
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().display().to_string();
    let guest_bin = dir.path().join("home/.cmux/bin");
    std::fs::create_dir_all(&guest_bin).unwrap();
    // The machine's own pretty-printed history (keys sorted, nested objects): its turn's `seq` among them.
    let history = match newest {
        Some(seq) => format!(
            "{{\n  \"sessionId\": \"sess-1\",\n  \"turns\": [\n    {{\n      \"agentStart\": {{\n        \"readyMs\": 2241\n      }},\n      \"seq\": {seq},\n      \"status\": \"completed\"\n    }}\n  ]\n}}"
        ),
        None => "{\n  \"sessionId\": \"sess-1\",\n  \"turns\": []\n}".to_owned(),
    };
    // `acp history --json` ends its JSON with a newline, as the machine's does.
    std::fs::write(dir.path().join("history"), format!("{history}\n")).unwrap();
    let cmux_tui = format!(
        "#!/bin/sh\n\
         echo \"$*\" >> '{root}/log'\n\
         case \"$2\" in\n\
         history) cat '{root}/history' ;;\n\
         wait) case \"$*\" in *--until*) sleep {start_wait_s}; exit 3 ;; esac ;;\n\
         last) echo '{{\"sessionId\":\"sess-1\",\"replies\":[\"5\"]}}' ;;\n\
         esac\n"
    );
    let tool = guest_bin.join("cmux-tui");
    std::fs::write(&tool, cmux_tui).unwrap();
    std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).unwrap();
    let began = std::time::Instant::now();
    let ran = cmux_process::Command::new("sh")
        .arg("-c")
        .arg(format!("{GUEST_PRELUDE}{script}"))
        .env("HOME", dir.path().join("home"))
        .output()
        .unwrap();
    let took = began.elapsed();
    let log = std::fs::read_to_string(dir.path().join("log")).unwrap_or_default();
    (log, String::from_utf8_lossy(&ran.stdout).into_owned(), took)
}

/// cmux#73990: the link wait gave up after the sent turn had already run whole, and the exec read's
/// `acp wait --until running` then blocked its whole 20 s slice on a turn that never started again: every
/// `cmux chat --on vm --wait` answered 22.7 s after its reply. A read whose history already shows a turn after the
/// send's baseline skips the start wait, and answers that turn in the time of its reads (budget: 2 s here, where
/// the stand-in's start wait alone would take 20).
#[cfg(unix)]
#[test]
fn a_read_after_the_sent_turn_already_ended_answers_it_without_waiting_for_a_start() {
    let script = turn_wait_script("sess-1", 20, false, 3);
    let (log, stdout, took) = run_wait_read(&script, Some(4), 20);
    assert!(!log.contains("--until running"), "no start wait: {log}");
    assert!(took < Duration::from_secs(2), "answered in {took:?}: {log}");
    let polled = sections(&stdout);
    assert!(waited_for_start(&polled), "read again at once, never after a pause: {stdout}");
    assert_eq!(last_turn(polled.get("history")).map(|turn| turn.seq), Some(4), "{stdout}");
    assert_eq!(polled.get("lastexit").map(|code| code.trim()), Some("0"), "{stdout}");
}

/// The history shows only the turn before the send (or none, a fresh chat): the read still waits for the sent
/// turn to start, so the turn before it is never the answer.
#[cfg(unix)]
#[test]
fn a_read_before_the_sent_turn_started_still_waits_for_its_start() {
    for (newest, baseline) in [(Some(3), 3), (None, 0)] {
        let script = turn_wait_script("sess-1", 20, false, baseline);
        let (log, stdout, _) = run_wait_read(&script, newest, 0);
        assert!(log.contains("acp wait sess-1 --timeout 20 --until running"), "{log}");
        assert!(stdout.contains("@@startedexit 3"), "{stdout}");
    }
}

/// The whole wait of a fresh chat whose link could not be read, after its turn ended: one exec read answers it,
/// with no start wait in it.
#[test]
fn a_fresh_chat_s_exec_wait_answers_an_ended_turn_in_one_read() {
    let ended = "@@startedexit 0\n@@started\nsess-1 seen\n@@wait 0\n@@history\n\
                 {\"turns\":[{\"seq\":1,\"status\":\"completed\",\"endedAt\":12}]}\n\
                 @@last\n{\"sessionId\":\"sess-1\",\"replies\":[\"hi\"]}\n@@lastexit 0\n";
    let mut fake = Fake::new(vec![exec_out(ended)]);
    let answer = json!({"machine_id": "vm-1", "session_id": "sess-1"});
    let began = fake.now();
    let deadline = Deadline::of(&existing(true), began);
    let Outcome::Done(answer) =
        wait_turn(&mut fake, &existing(true), "vm-1", "sess-1", (0, None, None), answer, deadline)
    else {
        panic!("{:?}", fake.ran)
    };
    assert_eq!(answer["reply"], "hi", "{answer}");
    assert_eq!(fake.ran.len(), 1, "{:?}", fake.ran);
    assert_eq!(fake.paused, Duration::ZERO);
    let read = script(&fake.ran[0]);
    assert!(read.contains("-gt 0 ]; then o='sess-1 seen'"), "{read}");
}
