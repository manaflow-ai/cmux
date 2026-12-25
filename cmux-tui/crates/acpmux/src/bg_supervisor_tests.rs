#![cfg(acpmux_tests_rest)]
use super::*;

fn spec(dir: &Path, id: &str, command: &str, gate: bool) -> Spec {
    let mut env = std::collections::BTreeMap::new();
    env.insert("PATH".to_owned(), "/usr/bin:/bin".to_owned());
    Spec {
        dir: dir.to_path_buf(),
        id: id.to_owned(),
        session_id: "s".to_owned(),
        command: command.to_owned(),
        cwd: dir.to_path_buf(),
        env,
        segment: bg_run::SEGMENT,
        retain_all: false,
        timeout_seconds: None,
        generation: "g1".to_owned(),
        description: None,
        notify: false,
        result_line: false,
        subagent: None,
        tool_call_id: None,
        gate,
    }
}

/// Runs `body` on a current-thread runtime with the supervisor's wakes, as `serve` does.
fn on_loop<F: std::future::Future<Output = ()>>(body: impl FnOnce(Wakes) -> F) {
    let rt = runtime().unwrap();
    let local = tokio::task::LocalSet::new();
    local.block_on(&rt, async move {
        let (wakes, _stop) = wakes().unwrap();
        body(wakes).await;
    });
}

fn output(dir: &Path, id: &str) -> String {
    let out = bg_run::read_output(dir, id, Some(0), 1 << 20).unwrap();
    String::from_utf8_lossy(&out.data).into_owned()
}

/// The thread [`many_tasks_run_and_end_on_one_thread`] drives its loop on. A thread spawned
/// unnamed takes its creator's name on Linux, so this name and [`RUNTIME_THREAD`] count every
/// thread the supervisor makes, and none another test running beside it makes (the count of the
/// whole process grew with them: "threads 19 -> 36" in CI run 46297576926, "7 -> 25" on rbx).
const MANY_THREAD: &str = "bgsup-many";

#[test]
fn many_tasks_run_and_end_on_one_thread() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().to_path_buf();
    let d = dir.clone();
    let threads = std::thread::Builder::new()
        .name(MANY_THREAD.to_owned())
        .spawn(move || many_tasks_on_one_loop(d))
        .unwrap()
        .join()
        .unwrap();
    for i in 0..20 {
        let r = bg_run::read_record(&dir, &format!("t{i}")).unwrap();
        assert_eq!(r.exit_code, Some(i % 3), "task {i}");
        assert!(r.ended_at.is_some());
        assert!(!bg_run::ctl_path(&dir, &format!("t{i}")).exists());
    }
    // No thread per task: the loop's own and at most the runtime's small blocking pool.
    if let Some((before, peak)) = threads {
        assert!(peak <= before + 2, "threads {before} -> {peak}");
    }
}

/// Runs 20 tasks on one supervisor loop on this thread: the supervisor's threads before, and once
/// every task ended while the runtime still runs (Linux only, else `None`).
fn many_tasks_on_one_loop(dir: PathBuf) -> Option<(usize, usize)> {
    let before = own_threads();
    let mut peak = None;
    let (dir, at_end) = (&dir, &mut peak);
    on_loop(|wakes| async move {
        let mut joins = Vec::new();
        for i in 0..20 {
            let mut started = start(
                spec(dir, &format!("t{i}"), &format!("echo out-{i}; exit {}", i % 3), false),
                format!("m-{i}"),
            )
            .unwrap();
            started.open_gate();
            joins.push(tokio::task::spawn_local(supervise(started, wakes.clone(), false)));
        }
        for j in joins {
            j.await.unwrap();
        }
        *at_end = own_threads();
    });
    before.zip(peak)
}

#[test]
fn a_gate_runs_the_command_only_once_opened() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().to_path_buf();
    let d = dir.clone();
    on_loop(|wakes| async move {
        let dir = d;
        let mut open =
            start(spec(&dir, "open", "echo ran; exit 7", true), "m-open".into()).unwrap();
        let pid = open.pid();
        assert_eq!(bg_run::read_record(&dir, "open").unwrap().pid, pid);
        open.open_gate();
        supervise(open, wakes.clone(), false).await;
        let mut closed = start(spec(&dir, "closed", "echo ran", true), "m-closed".into()).unwrap();
        closed.close_gate();
        supervise(closed, wakes.clone(), false).await;
        // A closed gate and a stop at once (an unanswered start): the stop's SIGTERM may reach
        // the shell before it reads the gate, so its exit is either; the command never runs.
        let mut stopped =
            start(spec(&dir, "stopped", "echo ran", true), "m-stopped".into()).unwrap();
        stopped.close_gate();
        supervise(stopped, wakes, true).await;
    });
    let open = bg_run::read_record(&dir, "open").unwrap();
    assert_eq!(open.exit_code, Some(7));
    assert!(output(&dir, "open").contains("ran"));
    let closed = bg_run::read_record(&dir, "closed").unwrap();
    assert_eq!(closed.exit_code, Some(GATE_CLOSED));
    assert!(!output(&dir, "closed").contains("ran"));
    let stopped = bg_run::read_record(&dir, "stopped").unwrap();
    assert!(stopped.stopped);
    assert!(stopped.ended_at.is_some() || stopped.exit_code.is_some() || stopped.signal.is_some());
    assert!(!output(&dir, "stopped").contains("ran"));
}

#[test]
fn a_stop_line_of_its_generation_stops_the_task_at_once() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().to_path_buf();
    let began = std::time::Instant::now();
    let d = dir.clone();
    on_loop(|wakes| async move {
        let dir = d;
        let started = start(spec(&dir, "long", "sleep 600", false), "m-long".into()).unwrap();
        let d = dir.clone();
        tokio::task::spawn_local(async move {
            tokio::time::sleep(Duration::from_millis(200)).await;
            assert!(bg_run::request_stop(&d, "long", "g1"));
        });
        supervise(started, wakes, false).await;
    });
    let r = bg_run::read_record(&dir, "long").unwrap();
    assert!(r.stopped);
    assert_eq!(r.signal, Some(libc::SIGTERM));
    // Ended on its SIGTERM: no 5 s grace.
    assert!(began.elapsed() < GRACE, "{:?}", began.elapsed());
}

#[test]
fn output_is_kept_whole_across_many_reads() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().to_path_buf();
    let d = dir.clone();
    on_loop(|wakes| async move {
        let dir = d;
        let started = start(spec(&dir, "chatty", "seq 1 20000", false), "m-c".into()).unwrap();
        supervise(started, wakes, false).await;
    });
    let text = output(&dir, "chatty");
    let expected: String = (1..=20000).map(|n| format!("{n}\n")).collect();
    assert_eq!(text, expected);
}

#[test]
fn each_build_has_its_own_socket() {
    let a = crate::self_command::SelfCommand::new("/bin/sh".into(), Vec::new());
    let b = crate::self_command::SelfCommand::new("/bin/ls".into(), Vec::new());
    let (Some(sa), Some(sb)) = (socket_for(&a), socket_for(&b)) else { return };
    assert_ne!(sa, sb);
    assert_eq!(socket_for(&a), Some(sa));
}

/// The threads named [`MANY_THREAD`] or [`RUNTIME_THREAD`] (Linux: `/proc/self/task/*/comm`).
fn own_threads() -> Option<usize> {
    let tasks = std::fs::read_dir("/proc/self/task").ok()?;
    let named = |task: std::fs::DirEntry| std::fs::read_to_string(task.path().join("comm")).ok();
    Some(
        tasks
            .filter_map(|t| t.ok().and_then(named))
            .filter(|comm| [MANY_THREAD, RUNTIME_THREAD].contains(&comm.trim_end()))
            .count(),
    )
}

#[test]
fn serve_exits_promptly_when_last_task_ends_without_1hz_polling() -> anyhow::Result<()> {
    let tmp = cmux_unix_socket::short_test_dir("bg-serve-wake");
    let sock = tmp.path().join("sup.sock");
    let listener = std::os::unix::net::UnixListener::bind(&sock)?;
    listener.set_nonblocking(true)?;
    let dir = tmp.path().to_path_buf();
    let rt = runtime()?;
    let local = tokio::task::LocalSet::new();
    let elapsed = local.block_on(&rt, async move {
        let (wakes, stop_tx) = wakes()?;
        let sock_client = sock.clone();
        let dir_client = dir.clone();
        let client = tokio::task::spawn_local(async move {
            use tokio::io::{AsyncBufReadExt, AsyncWriteExt};
            let stream = tokio::net::UnixStream::connect(&sock_client).await?;
            let (read, mut write) = stream.into_split();
            let line = serde_json::to_string(&spec(&dir_client, "quick", "sleep 0.15", false))?;
            write.write_all(format!("{line}\n").as_bytes()).await?;
            let mut reader = tokio::io::BufReader::new(read);
            let mut reply = String::new();
            reader.read_line(&mut reply).await?;
            // Ask supervisor to stop right after accepting the short task.
            let _ = stop_tx.send(true);
            anyhow::Ok(())
        });
        let began = std::time::Instant::now();
        serve_with(listener, &sock, wakes, Duration::from_secs(60)).await?;
        client.await??;
        anyhow::Ok(began.elapsed())
    })?;
    // Previously `serve` could wait up to a full 1 s polling tick after the task ended;
    // with `LiveGuard` + `Notify`, it wakes immediately once the ~150 ms task exits.
    assert!(
        elapsed < Duration::from_millis(750),
        "serve_with took {elapsed:?} to exit after a 150 ms task"
    );
    Ok(())
}
