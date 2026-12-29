use super::*;

/// A host whose umask is 002 (a Linux account in a shared group): the home and
/// the log a daemon start makes are owner-only all the same, nothing the daemon
/// makes in its home is writable by the group, and the next start finds
/// nothing to refuse (ergo-walk2, 2026-10-25: "daemon run/start on a host with
/// umask 002 -> refuses group-writable ~/.acpmux and daemon.log").
#[test]
fn a_daemon_started_under_umask_002_keeps_its_home_owner_only() {
    use std::os::unix::fs::PermissionsExt;
    let dir = scratch("umask");
    // Missing: `daemon start` makes it.
    let home = dir.join("h");
    let cli = |args: &[&str]| umask_002_cli(&dir, &home, args);
    let _stop = ShutDown(dir.clone(), home.clone());
    let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
    for start in ["first", "second"] {
        let out = cli(&["daemon", "start"]);
        assert!(
            out.status.success(),
            "{start} start: {}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        assert_eq!(mode(&home), 0o700, "{start} start: the home");
        assert_eq!(mode(&home.join("daemon.log")), 0o600, "{start} start: the log");
        let status = cli(&["daemon", "status"]);
        assert!(status.status.success(), "{}", String::from_utf8_lossy(&status.stderr));
        let shutdown = cli(&["daemon", "shutdown"]);
        assert!(shutdown.status.success(), "{}", String::from_utf8_lossy(&shutdown.stderr));
        let loose = writable_by_others(&home);
        assert!(loose.is_empty(), "{start} start left paths the group may write: {loose:?}");
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// `daemon run` for home `home` and socket `socket`, once it reported ready: its store on disk
/// and one stand-in agent harness configured.
async fn ready_daemon(dir: &Path, home: &Path, socket: &Path) -> std::process::Child {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    std::fs::write(
        home.join("config.json"),
        json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake", "permissionPolicy": "approve-all"}).to_string(),
    )
    .unwrap();
    let mut output_log = std::fs::File::create(dir.join("daemon.stdout.log")).unwrap();
    let error_log = std::fs::File::create(dir.join("daemon.stderr.log")).unwrap();
    let mut child = daemon_env::command(dir, daemon_env::Agents::StandIn, &[])
        .args(["daemon", "run", "--listen", "127.0.0.1:0", "--ready-fd", "1"])
        .args(["--log", "warn"])
        .env("ACPMUX_HOME", home)
        .env("ACPMUX_SOCKET", socket)
        .env("ACPMUX_LOGIN_ENV", "0")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::from(error_log))
        .spawn()
        .unwrap();
    // Keep draining the daemon's readiness pipe after the first line. The daemon logs to the
    // inherited stream too; closing it after readiness produced BrokenPipe errors during shutdown.
    // Keep both output streams for a failure diagnostic, outside the home these tests remove.
    let stdout = child.stdout.take().unwrap();
    let (ready_tx, ready_rx) = tokio::sync::oneshot::channel();
    tokio::task::spawn_blocking(move || {
        let mut ready_tx = Some(ready_tx);
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            let _ = writeln!(output_log, "{line}");
            if let Ok(value) = serde_json::from_str::<Value>(&line)
                && value["ready"] == true
                && let Some(tx) = ready_tx.take()
            {
                let _ = tx.send(());
            }
        }
    });
    let ready = tokio::time::timeout(Duration::from_secs(20), ready_rx).await;
    match ready {
        Ok(Ok(())) => {}
        Ok(Err(_)) => {
            let _ = child.kill();
            panic!("the daemon exited without a readiness line: {:?}", child.wait());
        }
        Err(_) => {
            let _ = child.kill();
            panic!("the daemon did not report readiness in time: {:?}", child.wait());
        }
    }
    child
}

/// The daemon's exit status within `budget`; it is killed when it is still running then.
async fn exit_within(
    child: &mut std::process::Child,
    budget: Duration,
) -> Option<std::process::ExitStatus> {
    let start = Instant::now();
    while start.elapsed() < budget {
        if let Some(status) = child.try_wait().unwrap() {
            return Some(status);
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let _ = child.kill();
    let _ = child.wait();
    None
}

/// A test harness that removes its temporary home also ends the daemon it started there
/// (a macOS host, 2026-10-29: two nightly daemons ran 8 days under a removed Python `mkdtemp`
/// home). The daemon stops normally, with a live chat, and its shutdown's last saves never make
/// the removed home again.
#[tokio::test]
async fn a_daemon_whose_home_is_removed_stops() {
    let dir = scratch("gone");
    let home = dir.join("h");
    std::fs::create_dir(&home).unwrap();
    let socket = home.join("s.sock");
    let mut child = ready_daemon(&dir, &home, &socket).await;
    let mut rpc = Rpc::connect(&socket).await;
    rpc.call(
        "session/new",
        json!({"cwd": dir, "mcpServers": [], "_meta": {"acpmux": {"name": "gone"}}}),
    )
    .await;
    // The chat's own writes (its log, the agent's start) may land in a folder while it is being
    // removed (ENOTEMPTY), as a harness's `rmtree` would meet them too: remove again until the
    // home is gone. A daemon that kept writing is still caught by the bound, and one that made
    // the home again after it stopped by the check below.
    let removing = Instant::now();
    loop {
        match std::fs::remove_dir_all(&home) {
            Ok(()) => break,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => break,
            Err(e) if removing.elapsed() < Duration::from_secs(5) => {
                eprintln!("removing the home again: {e}");
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
            Err(e) => panic!("the home could not be removed in 5 s: {e}"),
        }
    }
    let status = exit_within(&mut child, acpmux::daemon::EXIT_BUDGET).await;
    let status = status.expect("the daemon still ran after its home was removed");
    assert!(status.success(), "{status:?}");
    assert!(!home.exists(), "the stopping daemon made its removed home again: {:?}", tree(&home));
    let _ = std::fs::remove_dir_all(&dir);
}

/// A home moved away and made again at the same path is another home: the daemon of the old
/// one stops, and never serves or locks the new one.
#[tokio::test]
async fn a_daemon_whose_home_is_replaced_stops() {
    let dir = scratch("swap");
    let home = dir.join("h");
    std::fs::create_dir(&home).unwrap();
    let socket = home.join("s.sock");
    let mut child = ready_daemon(&dir, &home, &socket).await;
    // The startup's own writes (the chat index, the model probes' folder) end first, so the
    // home is replaced under a daemon that only serves and stops. A write in that window is
    // `tests/lost_home_writes.rs`'s.
    let mut rpc = Rpc::connect(&socket).await;
    let started = Instant::now();
    while rpc.call("_acpmux/status", json!({})).await["loading"]["startupDone"] != true {
        assert!(started.elapsed() < Duration::from_secs(20), "the startup never ended");
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    drop(rpc);
    std::fs::rename(&home, dir.join("h.old")).unwrap();
    std::fs::create_dir(&home).unwrap();
    let status = exit_within(&mut child, acpmux::daemon::EXIT_BUDGET).await;
    let status = status.expect("the daemon still ran after its home was replaced");
    assert!(status.success(), "{status:?}");
    assert!(!socket.exists(), "the old home's daemon bound the new home's socket");
    let left: Vec<_> = std::fs::read_dir(&home).unwrap().map(|e| e.unwrap().file_name()).collect();
    assert!(left.is_empty(), "the old home's daemon wrote into the new home: {left:?}");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Moving a parent changes no entry inside the home itself. It must still stop an idle daemon.
#[tokio::test]
async fn a_daemon_whose_home_ancestor_is_renamed_stops() {
    let dir = scratch("ancestor");
    let parent = dir.join("parent");
    let home = parent.join("h");
    std::fs::create_dir_all(&home).unwrap();
    let mut child = ready_daemon(&dir, &home, &home.join("s.sock")).await;
    std::fs::rename(&parent, dir.join("moved")).unwrap();
    let status = exit_within(&mut child, acpmux::daemon::EXIT_BUDGET).await;
    let status = status.expect("ancestor rename left the daemon running");
    assert!(
        status.success(),
        "ancestor rename exit {status:?}\nstdout:\n{}\nstderr:\n{}",
        std::fs::read_to_string(dir.join("daemon.stdout.log")).unwrap_or_default(),
        std::fs::read_to_string(dir.join("daemon.stderr.log")).unwrap_or_default(),
    );
    assert!(!parent.exists(), "shutdown recreated the renamed ancestor");
    let _ = std::fs::remove_dir_all(&dir);
}

/// Replacing a symlink outside the original socket directory produces no event inside it.
#[tokio::test]
async fn a_daemon_whose_socket_ancestor_is_retargeted_stops() {
    let dir = scratch("retarget");
    let home = dir.join("h");
    let first = dir.join("first");
    let second = dir.join("second");
    for path in [&home, &first, &second] {
        std::fs::create_dir(path).unwrap();
    }
    let link = dir.join("link");
    std::os::unix::fs::symlink(&first, &link).unwrap();
    let mut child = ready_daemon(&dir, &home, &link.join("s.sock")).await;
    let replacement = dir.join("replacement");
    std::os::unix::fs::symlink(&second, &replacement).unwrap();
    std::fs::rename(replacement, &link).unwrap();
    let status = exit_within(&mut child, acpmux::daemon::EXIT_BUDGET).await;
    assert!(status.expect("retargeting a socket ancestor left the daemon running").success());
    assert_eq!(std::fs::read_dir(second).unwrap().count(), 0);
    let _ = std::fs::remove_dir_all(&dir);
}

/// A socket removed on its own (a cleanup of the folder that holds it) under a daemon that still
/// holds its home and lock: the daemon binds it again and serves on, so commands reach it within
/// seconds. Before, a Mac daemon whose watch missed the removal ran on with the lock and no socket,
/// and every command waited out "holds daemon.lock but does not answer" (a macOS host, 2026-11-02);
/// one whose watch saw it stopped. Both layouts: the socket in the home (the default), and in a
/// folder of its own (on a Mac the socket is seen through its folder, cx-n1nrjk). A second removal
/// is bound again too.
#[tokio::test]
async fn a_daemon_whose_socket_is_removed_binds_it_again() {
    for (tag, own_folder) in [("sockgone", false), ("sockrun", true)] {
        let dir = scratch(tag);
        let home = dir.join("h");
        let run = dir.join("run");
        for path in [&home, &run] {
            std::fs::create_dir(path).unwrap();
        }
        let socket = if own_folder { run.join("s.sock") } else { home.join("s.sock") };
        let mut child = ready_daemon(&dir, &home, &socket).await;
        let pid =
            Rpc::connect(&socket).await.call("_acpmux/status", json!({})).await["pid"].clone();
        for round in 1..=2 {
            std::fs::remove_file(&socket).unwrap();
            let started = Instant::now();
            let status = loop {
                if let Ok(Ok(stream)) = tokio::time::timeout(
                    Duration::from_millis(500),
                    tokio::net::UnixStream::connect(&socket),
                )
                .await
                {
                    drop(stream);
                    break Rpc::connect(&socket).await.call("_acpmux/status", json!({})).await;
                }
                if let Some(exit) = child.try_wait().unwrap() {
                    panic!(
                        "{tag}: the daemon exited ({exit:?}) after its socket was removed (round {round})\nstderr:\n{}",
                        std::fs::read_to_string(dir.join("daemon.stderr.log")).unwrap_or_default()
                    );
                }
                assert!(
                    started.elapsed() < Duration::from_secs(5),
                    "{tag}: no daemon answered at the socket 5 s after it was removed (round {round})"
                );
                tokio::time::sleep(Duration::from_millis(50)).await;
            };
            assert_eq!(status["pid"], pid, "{tag}: another daemon answered (round {round})");
        }
        assert!(child.try_wait().unwrap().is_none(), "{tag}: the daemon stopped");
        let _ = child.kill();
        let _ = child.wait();
        let _ = std::fs::remove_dir_all(&dir);
    }
}

/// The acquired identity is a startup boundary: replacement must not receive config/store writes.
// The deterministic lock-held marker exists only in debug daemon builds.
#[cfg(debug_assertions)]
#[tokio::test]
async fn a_home_replaced_after_lock_acquisition_receives_no_startup_writes() {
    let dir = scratch("startup-swap");
    let home = dir.join("h");
    std::fs::create_dir(&home).unwrap();
    let mut child = daemon_env::command(&dir, daemon_env::Agents::StandIn, &[])
        .args(["daemon", "run", "--listen", "127.0.0.1:0", "--ready-fd", "1"])
        .env("ACPMUX_HOME", &home)
        .env("ACPMUX_SOCKET", home.join("s.sock"))
        .env("ACPMUX_LOGIN_ENV", "0")
        .env("ACPMUX_TEST_HOLD_AFTER_LOCK", "1")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::inherit())
        .spawn()
        .unwrap();
    let stdout = child.stdout.take().unwrap();
    let replacement_home = home.clone();
    let old_home = dir.join("old");
    let replaced = tokio::task::spawn_blocking(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if line == "acpmux-test-lock-held" {
                std::fs::rename(&replacement_home, old_home).unwrap();
                std::fs::create_dir(&replacement_home).unwrap();
                return true;
            }
        }
        false
    });
    let status = exit_within(&mut child, acpmux::daemon::EXIT_BUDGET).await;
    assert!(replaced.await.unwrap(), "startup seam was not reached");
    assert!(!status.expect("startup did not stop").success());
    assert_eq!(std::fs::read_dir(&home).unwrap().count(), 0, "startup wrote into the replacement");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A command whose `ACPMUX_SOCKET` is not the socket its home's running daemon serves fails at
/// once, naming the one it serves, instead of starting a daemon that waits out the handover
/// budget on the lock that daemon holds. A listing, which never starts one, fails as fast instead of waiting out
/// the budget for a socket that daemon will never serve.
#[tokio::test]
async fn a_socket_the_homes_daemon_does_not_serve_fails_fast() {
    let dir = scratch("other");
    let home = dir.join("h");
    std::fs::create_dir(&home).unwrap();
    let socket = home.join("acpmux.sock");
    let mut child = ready_daemon(&dir, &home, &socket).await;
    let wrong = home.join("other.sock");
    let started = Instant::now();
    let out = daemon_env::acpmux(&dir)
        .args(["ls"])
        .env("ACPMUX_HOME", &home)
        .env("ACPMUX_SOCKET", &wrong)
        .env("ACPMUX_LOGIN_ENV", "0")
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    let took = started.elapsed();
    unsafe {
        libc::kill(child.id() as i32, libc::SIGTERM);
    }
    let stopped = exit_within(&mut child, acpmux::daemon::EXIT_BUDGET).await;
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "{stderr}");
    assert!(stderr.contains(&format!("serves {}", socket.display())), "{stderr}");
    assert!(took < acpmux::daemon::HANDOVER_BUDGET, "failed after {took:?}");
    assert!(stopped.is_some(), "the daemon did not stop on SIGTERM");

    // The home's daemon serves a socket of its own choosing, and the command asks for the
    // home's default one: the socket the lock records names it.
    let custom = home.join("custom.sock");
    let mut child = ready_daemon(&dir, &home, &custom).await;
    let started = Instant::now();
    let out = daemon_env::acpmux(&dir)
        .args(["ls"])
        .env("ACPMUX_HOME", &home)
        .env("ACPMUX_LOGIN_ENV", "0")
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    let took = started.elapsed();
    unsafe {
        libc::kill(child.id() as i32, libc::SIGTERM);
    }
    let stopped = exit_within(&mut child, acpmux::daemon::EXIT_BUDGET).await;
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "{stderr}");
    assert!(stderr.contains(&format!("serves {}", custom.display())), "{stderr}");
    assert!(took < acpmux::daemon::HANDOVER_BUDGET, "failed after {took:?}");
    assert!(stopped.is_some(), "the daemon did not stop on SIGTERM");
    let _ = std::fs::remove_dir_all(&dir);
}

/// A command whose `ACPMUX_HOME` is missing (a test's removed temporary home) starts no daemon
/// and does not make the folder again: a daemon there would run beside the one still on the
/// removed files.
/// (`chats list` starts a daemon when none runs; a listing, `ls`, never does.)
#[test]
fn a_command_in_a_missing_home_starts_no_daemon() {
    let dir = scratch("nohome");
    let home = dir.join("tmp7uxt3tq_/.acpmux");
    let out = daemon_env::acpmux(&dir)
        .args(["chats", "list"])
        .env("ACPMUX_HOME", &home)
        .env("ACPMUX_SOCKET", home.join("acpmux.sock"))
        .env("ACPMUX_LOGIN_ENV", "0")
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "{stderr}");
    assert!(stderr.contains("does not exist"), "{stderr}");
    assert!(!dir.join("tmp7uxt3tq_").exists(), "the command made the removed home again");
    let _ = std::fs::remove_dir_all(&dir);
}

/// The same with a systemd unit installed (a Linux machine running `acpmux.service`): the
/// command refuses before it asks systemd anything, since starting the unit for that home would
/// make it again (review of #27796).
#[cfg(target_os = "linux")]
#[test]
fn a_command_in_a_missing_home_starts_no_systemd_unit() {
    use std::os::unix::fs::PermissionsExt;
    let dir = scratch("nounit");
    let home = dir.join("tmp7uxt3tq_/.acpmux");
    let bin = dir.join("bin");
    std::fs::create_dir(&bin).unwrap();
    let asked = dir.join("systemctl-asked");
    let systemctl = bin.join("systemctl");
    std::fs::write(
        &systemctl,
        format!("#!/bin/sh\necho \"$@\" >> '{}'\necho loaded\nexit 0\n", asked.display()),
    )
    .unwrap();
    std::fs::set_permissions(&systemctl, std::fs::Permissions::from_mode(0o755)).unwrap();
    let path = format!("{}:{}", bin.display(), std::env::var("PATH").unwrap_or_default());
    let out = daemon_env::acpmux(&dir)
        .args(["chats", "list"])
        .env("PATH", path)
        .env("ACPMUX_HOME", &home)
        .env("ACPMUX_SOCKET", home.join("acpmux.sock"))
        .env("ACPMUX_LOGIN_ENV", "0")
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "{stderr}");
    assert!(stderr.contains("does not exist"), "{stderr}");
    assert!(!asked.exists(), "systemctl was asked: {:?}", std::fs::read_to_string(&asked));
    assert!(!dir.join("tmp7uxt3tq_").exists(), "the command made the removed home again");
    let _ = std::fs::remove_dir_all(&dir);
}

/// `ACPMUX_SOCKET` alone names another home's daemon (the Chief's): with that daemon down, a
/// command fails at once, naming the socket and its own home's, instead of starting a daemon
/// under this home's lock for that socket and waiting out the handover budget on it.
#[test]
fn a_socket_without_its_home_starts_no_daemon() {
    let dir = scratch("lone");
    let elsewhere = dir.join("chief");
    std::fs::create_dir(&elsewhere).unwrap();
    let socket = elsewhere.join("acpmux.sock");
    let out = daemon_env::acpmux(&dir)
        .args(["chats", "list"])
        .env("ACPMUX_SOCKET", &socket)
        .env("ACPMUX_LOGIN_ENV", "0")
        .stdin(std::process::Stdio::null())
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success(), "{stderr}");
    assert!(stderr.contains("share one home"), "{stderr}");
    assert!(stderr.contains(&socket.display().to_string()), "{stderr}");
    let default_home = daemon_env::home(&dir).join(".acpmux");
    assert!(
        !default_home.join("daemon.lock").exists(),
        "a daemon was started in {}",
        default_home.display()
    );
    let _ = std::fs::remove_dir_all(&dir);
}

/// Every path under `dir`, for a failure message.
fn tree(dir: &Path) -> Vec<PathBuf> {
    let mut found = Vec::new();
    let mut todo = vec![dir.to_path_buf()];
    while let Some(path) = todo.pop() {
        if let Ok(entries) = std::fs::read_dir(&path) {
            todo.extend(entries.map_while(Result::ok).map(|e| e.path()));
        }
        found.push(path);
    }
    found.sort();
    found
}

/// The stop line names who sent SIGTERM: after a NIGHTLY update relaunch on macOS the old daemon
/// got one about 1 s after the app quit and its agent host was lost with it, and its log said only
/// "SIGTERM" (manaflow-ai/cmuxterm-hq#6338). The sender here is a shell that stays up a while.
#[tokio::test]
async fn a_sigterm_stop_names_its_sender() {
    let dir = scratch("who");
    let home = dir.join("h");
    std::fs::create_dir(&home).unwrap();
    let socket = home.join("s.sock");
    let mut child = ready_daemon(&dir, &home, &socket).await;
    let mut sender = std::process::Command::new("/bin/sh")
        .args(["-c", &format!("kill -TERM {}; sleep 5", child.id())])
        .spawn()
        .unwrap();
    let status = exit_within(&mut child, Duration::from_secs(10)).await;
    let _ = sender.kill();
    let _ = sender.wait();
    assert!(status.is_some(), "the daemon still ran 10 s after SIGTERM");
    let log = std::fs::read_to_string(dir.join("daemon.stderr.log")).unwrap_or_default()
        + &std::fs::read_to_string(dir.join("daemon.stdout.log")).unwrap_or_default();
    let want = format!("stopping: SIGTERM from pid {} (", sender.id());
    assert!(log.contains(&want), "no {want:?} in the daemon's log:\n{log}");
    assert!(log.contains("sleep 5"), "the sender's command line is not named:\n{log}");
    let _ = std::fs::remove_dir_all(&dir);
}
