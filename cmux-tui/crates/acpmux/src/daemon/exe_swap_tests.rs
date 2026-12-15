use super::*;

/// The status of a real child that ends as `script` makes it.
fn ended(script: &str) -> std::process::ExitStatus {
    cmux_process::Command::new("sh")
        .args(["-c", script])
        .stdin(cmux_process::Stdio::null())
        .status()
        .unwrap()
}

#[test]
fn a_keepalive_launchd_job_exits_after_readiness_without_starting_a_successor() {
    let label = "com.cmux.acpmux.daemon.077f602dcb3c3936";
    for domain in ["system", "gui/501", "user/501"] {
        let restart = launchd_restart_plan(label, 501, 420, |job| {
            (job == format!("{domain}/{label}"))
                .then(|| "state = running\npid = 420\nproperties = keepalive | runatload\n".into())
        });
        assert_eq!(restart, ServiceRestart::ExitForLaunchd);
        // Only --version succeeds; any attempt to invoke this program as a daemon fails.
        let dir = tempfile::tempdir().unwrap();
        let installed = dir.path().join("acpmux");
        std::fs::write(&installed, "#!/bin/sh\n[ \"$1\" = --version ]\n").unwrap();
        use std::os::unix::fs::PermissionsExt as _;
        std::fs::set_permissions(&installed, std::fs::Permissions::from_mode(0o755)).unwrap();
        let mut steps = ExeSwap { installed, args: Vec::new(), restart };
        assert!(matches!(
            cmux_supervise_core::make_before_break(&mut steps, READY_WITHIN),
            Swapped::New
        ));
    }
}

#[test]
fn a_one_shot_aqua_job_needs_its_manager_to_restart_it() {
    let label = "com.cmux.acpmux.daemon.077f602dcb3c3936";
    let plan = launchd_restart_plan(label, 501, 420, |job| {
        (job == format!("gui/501/{label}"))
            .then(|| "\tpid = 420\n\t\tproperties = keepalive\n\tproperties = runatload\n".into())
    });
    assert_eq!(
        plan,
        ServiceRestart::Command(vec![
            "launchctl".into(),
            "kickstart".into(),
            "-k".into(),
            format!("gui/501/{label}")
        ])
    );
}

#[test]
fn only_acpmux_launchd_labels_are_supervised() {
    assert!(is_acpmux_launchd_label("com.acpmux.daemon"));
    assert!(is_acpmux_launchd_label("com.cmux.acpmux.daemon.077f602dcb3c3936"));
    assert!(!is_acpmux_launchd_label("0"));
    assert!(!is_acpmux_launchd_label("application.com.cmux.cmux"));
}

#[test]
fn a_launchagent_with_unusable_gui_output_uses_its_stable_label() {
    let label = "com.acpmux.daemon";
    let command = launchd_restart_plan(label, 501, 420, |_| None);
    assert_eq!(
        command,
        ServiceRestart::Command(vec![
            "launchctl".into(),
            "kickstart".into(),
            "-k".into(),
            format!("gui/501/{label}"),
        ])
    );
}

/// A Background-domain job (user/501) with no parseable pid is kickstarted there, not in gui/501, where launchd
/// has no such service (exit 113).
#[test]
fn a_launchagent_in_the_background_domain_is_kickstarted_there() {
    let label = "com.acpmux.daemon";
    let command = launchd_restart_plan(label, 501, 420, |job| {
        (job == format!("user/501/{label}")).then(|| "state = waiting\n".into())
    });
    assert_eq!(
        command,
        ServiceRestart::Command(vec![
            "launchctl".into(),
            "kickstart".into(),
            "-k".into(),
            format!("user/501/{label}"),
        ])
    );
}

#[test]
fn a_launchd_job_with_no_matching_pid_is_not_restarted_as_a_takeover() {
    let label = "com.cmux.acpmux.daemon.077f602dcb3c3936";
    let plan =
        launchd_restart_plan(label, 501, 420, |_| Some("state = running\npid = 419\n".into()));
    assert_eq!(plan, ServiceRestart::SupervisedButUnresolved { label: label.into(), pid: 420 });
    assert!(!matches!(plan, ServiceRestart::Unmanaged | ServiceRestart::Command(_)));
}

/// The restart child killed by the stop it issued (signal 15) handed over; one that exited
/// non-zero or died of another signal did not.
#[test]
fn a_restart_child_killed_by_sigterm_handed_over() {
    let restart = "systemctl --user restart --no-block acpmux.service";
    assert_eq!(restart_outcome(restart, ended("kill -TERM $$")), Ok(()));
    assert_eq!(restart_outcome(restart, ended("exit 0")), Ok(()));
    let failed = restart_outcome(restart, ended("exit 5")).unwrap_err();
    assert!(failed.starts_with(restart) && failed.contains('5'), "{failed}");
    let killed = restart_outcome(restart, ended("kill -KILL $$")).unwrap_err();
    assert!(killed.contains("signal: 9"), "{killed}");
    let hup = restart_outcome(restart, ended("kill -HUP $$"));
    assert!(hup.is_err(), "only the stop's own SIGTERM counts");
}

/// Before/after over one harness (cmuxterm-hq #19255 section 2: 33 of 33 handovers logged
/// "did not take over"): N restart children that die of SIGTERM, read as the old check did
/// (`status.success()`) and as `restart_outcome` does.
#[test]
fn handover_sigterm_before_and_after() {
    const N: usize = 8;
    let statuses: Vec<_> = (0..N).map(|_| ended("kill -TERM $$")).collect();
    let before = statuses.iter().filter(|s| !s.success()).count();
    let after = statuses.iter().filter(|s| restart_outcome("systemctl", **s).is_err()).count();
    eprintln!("handover-bench: {N} handovers, 'did not take over' before={before} after={after}");
    assert_eq!((before, after), (N, 0));
}

#[test]
fn the_take_over_daemon_writes_to_the_daemon_log() {
    let dir = tempfile::tempdir().unwrap();
    let log = dir.path().join("daemon.log");
    std::fs::write(&log, "before the update\n").unwrap();
    let (stdout, stderr) = successor_output(&log);
    let status = cmux_process::Command::new("sh")
        .args(["-c", "echo out; echo err >&2"])
        .stdin(cmux_process::Stdio::null())
        .stdout(stdout)
        .stderr(stderr)
        .status()
        .unwrap();
    assert!(status.success());
    assert_eq!(std::fs::read_to_string(&log).unwrap(), "before the update\nout\nerr\n");
}

#[test]
fn the_successor_gets_this_daemons_flags_but_not_its_fds() {
    let args: Vec<String> = [
        "acp",
        "daemon",
        "run",
        "--ready-fd",
        "3",
        "--memory",
        "--person-key-fd=4",
        "--take-over",
        "--handoff-unix-fd",
        "8",
        "--handoff-count=2",
        "--dev",
    ]
    .map(String::from)
    .to_vec();
    assert_eq!(handover_args(&args), ["acp", "daemon", "run", "--take-over", "--memory", "--dev"]);
}

/// The swap names its caller from the record the updater left (`update_caller.rs`), in its log
/// words and in the host's restart ledger file; with none (an older updater), "caller unknown".
#[test]
fn the_swap_names_who_asked_in_its_line_and_ledger_row_or_caller_unknown() {
    let home = tempfile::tempdir().unwrap();
    let installed = Path::new("/home/u/.local/bin/acpmux");
    let now = std::time::SystemTime::now();
    let older = caller_of_swap(
        home.path(),
        &home.path().join(".acpmux"),
        "the installed path was replaced",
        installed,
        now,
    );
    assert_eq!(older, "caller unknown");

    let asker = crate::update_caller::UpdateCaller {
        host: "host-a".into(),
        tool: "host update".into(),
        session: None,
        from: Some("b1".into()),
        to: Some("b2".into()),
    };
    let stamp = cmux_process::Command::new("sh")
        .args(["-c", &asker.stamp_script()])
        .env("HOME", home.path())
        .status()
        .unwrap();
    assert!(stamp.success());
    let asked = caller_of_swap(
        home.path(),
        &home.path().join(".acpmux"),
        "the installed path was replaced",
        installed,
        now,
    );
    assert_eq!(asked, "asked by host-a host update, from b1 to b2");

    let ledger = std::fs::read_to_string(crate::update_caller::ledger_path(home.path())).unwrap();
    let rows: Vec<serde_json::Value> =
        ledger.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
    assert_eq!(rows.len(), 2, "{ledger}");
    assert_eq!(rows[0]["who"], "caller unknown");
    assert_eq!(rows[1]["who"], "host-a host update");
    assert_eq!(rows[1]["step"], "exe swap");
    let why = rows[1]["why"].as_str().unwrap();
    assert!(why.contains("/home/u/.local/bin/acpmux") && why.ends_with("from b1 to b2"), "{why}");
}

/// The update watch holds a swap while chat starts are in flight, and swaps at the bound.
#[tokio::test(start_paused = true)]
async fn a_swap_holds_for_chat_starts_up_to_its_bound() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let none = AtomicUsize::new(0);
    assert!(hold_for_starts(&none, START_HOLD).await, "no start in flight held the swap");

    let starts = std::sync::Arc::new(AtomicUsize::new(1));
    let ends = starts.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(5)).await;
        ends.fetch_sub(1, Ordering::Relaxed);
    });
    let began = tokio::time::Instant::now();
    assert!(hold_for_starts(&starts, START_HOLD).await, "the start ended but the hold did not");
    assert!(began.elapsed() < Duration::from_secs(6));

    let stuck = AtomicUsize::new(1);
    let began = tokio::time::Instant::now();
    assert!(!hold_for_starts(&stuck, START_HOLD).await, "a stuck start held the swap forever");
    assert!(began.elapsed() >= START_HOLD && began.elapsed() < START_HOLD + Duration::from_secs(1));
}

#[test]
fn a_start_guard_counts_while_it_lives() {
    let before = STARTS.load(std::sync::atomic::Ordering::Relaxed);
    let guard = start_in_flight();
    assert!(STARTS.load(std::sync::atomic::Ordering::Relaxed) >= 1);
    drop(guard);
    let _ = before;
}

#[tokio::test(start_paused = true)]
async fn a_swap_holds_for_a_calm_host_up_to_its_bound() {
    let look = Duration::from_secs(5);
    assert!(hold_for_calm(|| false, LOAD_HOLD, look).await, "a calm host held the swap");

    let mut looks = 0;
    let began = tokio::time::Instant::now();
    let calm = hold_for_calm(
        || {
            looks += 1;
            looks < 4
        },
        LOAD_HOLD,
        look,
    )
    .await;
    assert!(calm, "the load fell but the hold did not end");
    assert_eq!(began.elapsed(), look * 3);

    let began = tokio::time::Instant::now();
    assert!(
        !hold_for_calm(|| true, LOAD_HOLD, look).await,
        "a host that never calms held it forever"
    );
    assert!(began.elapsed() >= LOAD_HOLD && began.elapsed() < LOAD_HOLD + look);
}

/// The owner app leaving ends the overload hold: an update quits the app before it replaces this
/// daemon, so a swap made while it is gone cuts no pane, and one held on landed under the
/// relaunched app's panes (Leo's NIGHTLY 2026-12-08, one drop per nightly update). Gone already at
/// the start ends it at once; gone later ends it then; an app that stays keeps the hold's bound.
#[tokio::test(start_paused = true)]
async fn the_owner_app_leaving_ends_the_overload_hold() {
    let look = Duration::from_secs(5);

    let (tx, rx) = tokio::sync::watch::channel(true);
    let began = tokio::time::Instant::now();
    assert!(until_owner_gone(rx, hold_for_calm(|| true, LOAD_HOLD, look)).await);
    assert_eq!(began.elapsed(), Duration::ZERO, "a gone app still held the swap");

    tx.send_replace(false);
    let rx = tx.subscribe();
    let began = tokio::time::Instant::now();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(7)).await;
        tx.send_replace(true);
    });
    assert!(until_owner_gone(rx, hold_for_calm(|| true, LOAD_HOLD, look)).await);
    assert_eq!(began.elapsed(), Duration::from_secs(7), "the app left but the hold went on");

    let (_tx, rx) = tokio::sync::watch::channel(false);
    let began = tokio::time::Instant::now();
    assert!(!until_owner_gone(rx, hold_for_calm(|| true, LOAD_HOLD, look)).await);
    assert!(began.elapsed() >= LOAD_HOLD, "a running app lost the overload hold");
}

/// A client's swap request (`request_swap`, the app's `_acpmux/shutdown` with `swapIfReplaced`) cuts
/// short a hold the update watch started: on a loaded Mac after Restart to Update the watch sat in
/// its overload hold (up to LOAD_HOLD), the app's ask went unheard, and the app waited its whole
/// 45 s `swapWithin` with no chat able to start (2026-12-01). An ask made before the hold began
/// counts too, and a hold that ends on its own still answers.
#[tokio::test(start_paused = true)]
async fn a_client_swap_request_cuts_short_the_watchs_hold() {
    let look = Duration::from_secs(5);

    let asked = std::sync::Arc::new(tokio::sync::Notify::new());
    let ask = asked.clone();
    let began = tokio::time::Instant::now();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(7)).await;
        ask.notify_one();
    });
    let held = unless_asked(&asked, hold_for_calm(|| true, LOAD_HOLD, look)).await;
    assert_eq!(held, None, "the overload hold outlived the client's ask");
    assert_eq!(began.elapsed(), Duration::from_secs(7));

    let starts = std::sync::atomic::AtomicUsize::new(1);
    asked.notify_one();
    assert_eq!(
        unless_asked(&asked, hold_for_starts(&starts, START_HOLD)).await,
        None,
        "an ask made before the hold began went unheard"
    );

    assert_eq!(unless_asked(&asked, hold_for_calm(|| false, LOAD_HOLD, look)).await, Some(true));
    let began = tokio::time::Instant::now();
    assert_eq!(unless_asked(&asked, hold_for_calm(|| true, LOAD_HOLD, look)).await, Some(false));
    assert!(began.elapsed() >= LOAD_HOLD);
}

/// A host update's lease (`cli/host_lock.rs`: its process keeps a flock on `update.lease`) holds
/// the swap; a lease nobody holds, or none at all, does not. A lane host, 2026-12-01: each
/// self-update pass the restart window held copied the new build in and put the old one back,
/// and the watch swapped on both.
#[test]
fn a_held_update_lease_holds_the_swap_and_a_free_one_does_not() {
    let dir = tempfile::tempdir().unwrap();
    let lease = dir.path().join("update.lease");
    assert!(!update_lease_held(&lease), "no lease file: no update");
    let holder = std::fs::File::create(&lease).unwrap();
    assert!(!update_lease_held(&lease), "a lease nobody holds");
    holder.try_lock().unwrap();
    assert!(update_lease_held(&lease), "the update's process holds it");
    drop(holder);
    assert!(!update_lease_held(&lease), "its process ended");
}

/// The same build put back at the installed path is no reason to swap; another build is.
#[test]
fn the_same_bytes_put_back_are_the_same_build() {
    let dir = tempfile::tempdir().unwrap();
    let (a, b, c) = (dir.path().join("a"), dir.path().join("b"), dir.path().join("c"));
    let body: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
    std::fs::write(&a, &body).unwrap();
    std::fs::write(&b, &body).unwrap();
    let mut other = body.clone();
    if let Some(last) = other.last_mut() {
        *last ^= 1;
    }
    std::fs::write(&c, &other).unwrap();
    assert!(same_bytes(&a, &b));
    assert!(!same_bytes(&a, &c), "one byte apart");
    assert!(!same_bytes(&a, &dir.path().join("missing")));
    #[cfg(target_os = "linux")]
    {
        let exe = std::env::current_exe().unwrap();
        let copy = dir.path().join("exe-copy");
        std::fs::copy(&exe, &copy).unwrap();
        assert!(same_build(&copy), "a copy of this very build");
        assert!(!same_build(&a));
    }
}
