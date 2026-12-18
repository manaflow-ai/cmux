//! The waits a hibernating harness hands to the daemon (`wait_handoff.rs`).

use super::*;

#[test]
fn a_sleep_is_run_again_with_what_is_left_of_it() {
    assert_eq!(plan("sleep 600", 0).as_deref(), Some("sleep 600s"));
    assert_eq!(plan("sleep 600", 240_000).as_deref(), Some("sleep 360s"));
    assert_eq!(plan("sleep 10m; echo done", 60_500).as_deref(), Some("sleep 540s ; echo done"));
    assert_eq!(
        plan("sleep 1.5h && echo 'ci done'", 0).as_deref(),
        Some("sleep 5400s && echo 'ci done'")
    );
    // One about to end ends on its own: the harness stays up the second or so it has left.
    assert_eq!(plan("sleep 30", 29_500), None);
    assert_eq!(plan("sleep 30", 40_000), None);
}

#[test]
fn the_waits_agents_run_are_handed_over() {
    // What Claude Code runs in the background to wait on a process.
    assert_eq!(
        plan("timeout 3700 tail --pid=1465811 -f /dev/null >/dev/null 2>&1; echo done", 700_000)
            .as_deref(),
        Some("timeout 3000s tail --pid=1465811 -f /dev/null ; echo done")
    );
    assert!(plan("cmux-gh wait pr o/r#54153 --sha abc123", 5_000).is_some());
    assert!(plan("/home/u/bin/glaeda-gh wait pr o/r#1 2>&1 | tail -20", 5_000).is_some());
    assert!(plan("acpmux pr-wait o/r#1", 0).is_some());
    assert!(plan("gh run watch 123 --exit-status", 0).is_some());
    assert!(plan("gh pr checks 12 --watch", 0).is_some());
    assert!(plan("timeout -k 5 1h gh run watch 9", 600_000).is_some_and(|c| c.contains("3000s")));
}

#[test]
fn anything_but_one_wait_keeps_the_harness_up() {
    for command in [
        // Work, not a wait.
        "npm run dev",
        "cargo test -p acpmux",
        "gh pr checks 12",
        "tail -f server.log",
        "cmux-gh land o/r#1",
        "glaeda-gh land o/r#1",
        // Expansion, groups and backgrounding: not run again.
        "sleep $DELAY",
        "sleep `cat f`",
        "(sleep 60)",
        "sleep 60 & echo x",
        "while true; do sleep 60; done",
        "sleep 60 > out.txt",
        "sleep 60 < in",
        "sleep 6\\0",
        // Two waits, or none.
        "sleep 60; sleep 60",
        "echo hi",
        // Work after a wait.
        "sleep 60 && make deploy",
        "sleep 60 | xargs rm",
        "sleep 60 &&",
        "'sleep 60",
    ] {
        assert_eq!(plan(command, 0), None, "{command}");
    }
}

#[test]
fn a_planned_command_quotes_what_it_must() {
    assert_eq!(
        plan("sleep 5m; echo \"it's done\"", 0).as_deref(),
        Some(r"sleep 300s ; echo 'it'\''s done'")
    );
}

#[test]
fn the_census_lets_the_waits_own_processes_by() {
    assert!(covers("/bin/bash -c source /x/snapshot.sh && eval 'sleep 600' < /dev/null"));
    assert!(covers("sleep 600"));
    assert!(covers("timeout 3700 tail --pid=1 -f /dev/null"));
    assert!(covers("/home/u/bin/cmux-gh wait run o/r/1"));
    assert!(covers("/usr/bin/python3 /home/u/bin/glaeda-gh wait pr o/r#1"));
    assert!(covers("gh api repos/o/r/pulls/1"));
    assert!(!covers("node /x/vite.js --port 5173"));
    assert!(!covers("cargo test"));
    assert!(!covers(""));
}

#[tokio::test]
async fn under_static_nothing_is_handed_over() {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    assert_eq!(hub.wait_handoffs(&session), None);
    hub.set_idle_policy(super::super::residency::IdlePolicyKind::AdaptiveV1);
    // No shell runs: nothing to hand over, and nothing keeps it up.
    assert_eq!(hub.wait_handoffs(&session), None);
    assert_eq!(hub.idle_ready(&session), Some(Vec::new()));
}

#[cfg(unix)]
mod handoff_order_tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    /// Writes a minimal fake `__bg-run` runner executable that speaks the `bg_spawn` protocol,
    /// records whether `HARNESS_PID` was still alive when the handoff armed, writes the task's
    /// record/lock/ctl FIFO, and exits cleanly when stopped via `bg_run::request_stop`.
    fn write_fake_bg_runner(path: &std::path::Path, order_log: &std::path::Path, harness_pid: u32) {
        let script = format!(
            r#"#!/usr/bin/env python3
import fcntl, json, os, select, sys, time

if len(sys.argv) < 2 or sys.argv[1] != "__bg-run":
    sys.exit(1)

spec = json.loads(sys.stdin.readline())
dir_path = spec["dir"]
tid = spec["id"]
os.makedirs(dir_path, exist_ok=True)

# Check whether the harness was STILL ALIVE when this replacement wait armed.
try:
    os.kill({harness_pid}, 0)
    harness_alive = True
except OSError:
    harness_alive = False

with open({order_log:?}, "a") as logf:
    logf.write(json.dumps({{"id": tid, "command": spec["command"], "harness_alive": harness_alive}}) + "\n")

lock_f = open(os.path.join(dir_path, f"{{tid}}.lock"), "w")
fcntl.flock(lock_f.fileno(), fcntl.LOCK_EX)

ctl_path = os.path.join(dir_path, f"{{tid}}.ctl")
if os.path.exists(ctl_path):
    os.unlink(ctl_path)
os.mkfifo(ctl_path)

rec = {{
    "id": tid,
    "session_id": spec["session_id"],
    "command": spec["command"],
    "cwd": spec["cwd"],
    "pid": os.getpid(),
    "started_at": int(time.time() * 1000),
    "ended_at": None,
    "exit_code": None,
    "signal": None,
    "stopped": False,
    "generation": spec["generation"],
    "description": spec.get("description"),
    "notify": spec.get("notify", False),
    "result_line": spec.get("result_line", False),
}}
rec_path = os.path.join(dir_path, f"{{tid}}.json")
with open(rec_path, "w") as f:
    json.dump(rec, f)

# Open FIFO read+write so `request_stop` (O_NONBLOCK) succeeds immediately.
ctl_fd = os.open(ctl_path, os.O_RDWR)

print(json.dumps({{"pid": os.getpid()}}), flush=True)
sys.stdout.close()

# Wait until `request_stop` writes the generation line (or bounded timeout for safety).
r, _, _ = select.select([ctl_fd], [], [], 15.0)
if r:
    os.read(ctl_fd, 256)
    rec["stopped"] = True
rec["ended_at"] = int(time.time() * 1000)
with open(rec_path, "w") as f:
    json.dump(rec, f)
os.close(ctl_fd)
lock_f.close()
"#,
            harness_pid = harness_pid,
            order_log = order_log.to_string_lossy(),
        );
        std::fs::write(path, script).unwrap();
        let mut perms = std::fs::metadata(path).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(path, perms).unwrap();
    }

    async fn hub_with_live_child(tag: &str) -> (Arc<Hub>, Arc<Session>, std::path::PathBuf, u32) {
        let dir = cmux_unix_socket::short_test_dir(tag);
        let fake = crate::manifest_path("/tests/fake_agent.py");
        let mut cfg: crate::config::Config = serde_json::from_value(json!({
            "harnesses": {"fake": {"argv": ["python3", fake]}},
            "defaultHarness": "fake",
        }))
        .unwrap();
        cfg.store.mode = crate::config::StoreMode::Memory;
        let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
        let hub = Hub::new(cfg, store);
        hub.set_idle_policy(super::super::residency::IdlePolicyKind::AdaptiveV1);
        let req = NewRequest { cwd: Some(dir.clone()), ..NewRequest::default() };
        let session = hub.new_session(req).await.unwrap();
        // Spawn a real live child harness process for the session.
        hub.child_for(&session).await.unwrap();
        let pid = session.child.lock().await.as_ref().expect("live child").pid;
        (hub, session, dir, pid)
    }

    fn pid_alive(pid: u32) -> bool {
        // SAFETY: signal 0 checks process existence without sending a signal.
        unsafe { libc::kill(pid as i32, 0) == 0 }
    }

    #[tokio::test]
    async fn handoff_waits_arm_before_hibernate_held_kills_the_harness() {
        let (hub, session, dir, pid) = hub_with_live_child("wh-order").await;
        let order_log = dir.join("order.jsonl");
        let runner = dir.join("fake-bg-runner.py");
        write_fake_bg_runner(&runner, &order_log, pid);
        hub.set_bg_runner(runner, crate::bg_run::SEGMENT);

        let seen = session.last_active.load(Ordering::SeqCst);
        let handoffs = vec![Handoff {
            command: "sleep 300s".into(),
            cwd: dir.to_string_lossy().into_owned(),
            description: Some("ci wait".into()),
        }];
        let res = hub.hibernate_with_handoffs(&session, handoffs, false, Some(seen), None).await;
        assert_eq!(res, Ok(true), "expected clean hibernation with armed handoff");
        assert!(hub.waking(&session), "session must be marked hibernated");
        assert!(session.child.lock().await.is_none(), "harness child must be detached");

        let log_text = std::fs::read_to_string(&order_log).unwrap();
        let entry: Value = serde_json::from_str(log_text.lines().next().unwrap()).unwrap();
        assert_eq!(
            entry["harness_alive"],
            json!(true),
            "replacement wait must arm BEFORE hibernate_held kills the harness: {entry}"
        );
        let task_id = entry["id"].as_str().unwrap().to_owned();
        let bg_dir = hub.bg_dir(&session);
        assert!(
            !crate::bg_run::notified_path(&bg_dir, &task_id).exists(),
            "committed handoff must remain armed to notify when it ends"
        );

        // Clean up the running fake runner and session bg dir.
        hub.cancel_handoffs(&session, &[task_id]).await;
        let _ = std::fs::remove_dir_all(&bg_dir);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn aborted_hibernation_cancels_armed_handoffs_quietly_and_keeps_harness_alive() {
        let (hub, session, dir, pid) = hub_with_live_child("wh-abort").await;
        let order_log = dir.join("order.jsonl");
        let runner = dir.join("fake-bg-runner.py");
        write_fake_bg_runner(&runner, &order_log, pid);
        hub.set_bg_runner(runner, crate::bg_run::SEGMENT);

        // Pass a stale `seen` so `hibernate_held` aborts after handoffs are armed.
        let stale_seen = session.last_active.load(Ordering::SeqCst).wrapping_add(1);
        let handoffs = vec![Handoff {
            command: "sleep 300s".into(),
            cwd: dir.to_string_lossy().into_owned(),
            description: Some("aborted wait".into()),
        }];
        let res =
            hub.hibernate_with_handoffs(&session, handoffs, false, Some(stale_seen), None).await;
        assert_eq!(res, Ok(false), "stale seen must abort hibernation");
        assert!(!hub.waking(&session), "aborted hibernation must clear hibernated mark");
        assert!(session.child.lock().await.is_some(), "harness must stay attached on abort");
        assert!(pid_alive(pid), "harness process must stay alive on abort");

        let log_text = std::fs::read_to_string(&order_log).unwrap();
        let entry: Value = serde_json::from_str(log_text.lines().next().unwrap()).unwrap();
        let task_id = entry["id"].as_str().unwrap().to_owned();
        let bg_dir = hub.bg_dir(&session);
        assert!(
            crate::bg_run::notified_path(&bg_dir, &task_id).exists(),
            "cancelled handoff must be marked notified so it cannot wake the still-running chat"
        );
        let rec = crate::bg_run::read_record(&bg_dir, &task_id).expect("record exists");
        assert!(rec.stopped, "cancelled handoff runner must have been stopped: {rec:?}");
        assert_eq!(session.queued(), 0, "cancelling a handoff must not queue a wakeup prompt");

        hub.detach_child(&session).await;
        let _ = std::fs::remove_dir_all(&bg_dir);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn partial_handoff_start_failure_rolls_back_earlier_armed_waits_without_killing_harness()
    {
        let (hub, session, dir, pid) = hub_with_live_child("wh-fail").await;
        let order_log = dir.join("order.jsonl");
        let runner = dir.join("fake-bg-runner.py");
        write_fake_bg_runner(&runner, &order_log, pid);
        hub.set_bg_runner(runner, crate::bg_run::SEGMENT);

        let seen = session.last_active.load(Ordering::SeqCst);
        let handoffs = vec![
            Handoff {
                command: "sleep 300s".into(),
                cwd: dir.to_string_lossy().into_owned(),
                description: Some("first wait".into()),
            },
            // Empty command makes `bg_start` fail deterministically after the first wait armed.
            Handoff {
                command: "   ".into(),
                cwd: dir.to_string_lossy().into_owned(),
                description: Some("bad wait".into()),
            },
        ];
        let res = hub.hibernate_with_handoffs(&session, handoffs, false, Some(seen), None).await;
        assert_eq!(res, Err(()), "partial start failure must return Err(())");
        assert!(!hub.waking(&session), "must not hibernate when handoff arming failed");
        assert!(session.child.lock().await.is_some(), "harness must stay attached");
        assert!(pid_alive(pid), "harness must remain alive with its original waits");

        let log_text = std::fs::read_to_string(&order_log).unwrap();
        let entry: Value = serde_json::from_str(log_text.lines().next().unwrap()).unwrap();
        let task_id = entry["id"].as_str().unwrap().to_owned();
        let bg_dir = hub.bg_dir(&session);
        assert!(
            crate::bg_run::notified_path(&bg_dir, &task_id).exists(),
            "rolled-back wait must be marked notified quietly"
        );
        let rec = crate::bg_run::read_record(&bg_dir, &task_id).expect("record exists");
        assert!(rec.stopped, "rolled-back wait runner must have been stopped: {rec:?}");

        hub.detach_child(&session).await;
        let _ = std::fs::remove_dir_all(&bg_dir);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
