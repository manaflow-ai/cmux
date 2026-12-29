//! A stopped or paused session ends what its MCP servers started, also what daemonized away from
//! them (`host/orphan.rs` `end_marked`): a customer's chrome-devtools-mcp servers each left a
//! headless Chrome reparented to launchd, which outlived its session by days.
//!
//! The fixture is a harness that starts a stand-in MCP server beside the fake agent, as a
//! harness's stdio servers run. The server starts a grandchild that daemonizes (fork, setsid,
//! fork, the middle one exits): the daemon is in no group of the harness and no longer under its
//! tree, as puppeteer's detached Chrome and its crashpad handler are. A process the test starts
//! itself stands for everything else on the machine: it must survive.

use super::*;

/// The stand-in MCP server: writes its pid, starts a grandchild that daemonizes and writes the
/// daemon's pid, then waits.
const SERVER: &str = r#"import os, sys, time
d = sys.argv[1]
open(os.path.join(d, "server.pid"), "w").write(str(os.getpid()))
if os.fork() == 0:
    os.setsid()
    if os.fork() == 0:
        open(os.path.join(d, "daemon.tmp"), "w").write(str(os.getpid()))
        os.rename(os.path.join(d, "daemon.tmp"), os.path.join(d, "daemon.pid"))
        time.sleep(600)
    os._exit(0)
time.sleep(600)
"#;

/// Whether `pid` runs (a zombie does not).
fn alive(pid: u32) -> bool {
    let out = std::process::Command::new("ps")
        .args(["-o", "stat=", "-p", &pid.to_string()])
        .output()
        .unwrap();
    let stat = String::from_utf8_lossy(&out.stdout);
    !stat.trim().is_empty() && !stat.trim_start().starts_with('Z')
}

/// `pid`'s parent, from `ps`.
fn ppid(pid: u32) -> Option<u32> {
    let out = std::process::Command::new("ps")
        .args(["-o", "ppid=", "-p", &pid.to_string()])
        .output()
        .ok()?;
    String::from_utf8_lossy(&out.stdout).trim().parse().ok()
}

/// The pid `file` holds, once it is written (test polling, bounded).
async fn pid_in(file: &Path) -> u32 {
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    loop {
        if let Some(pid) = std::fs::read_to_string(file).ok().and_then(|t| t.trim().parse().ok()) {
            return pid;
        }
        assert!(std::time::Instant::now() < deadline, "{} was never written", file.display());
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

/// Stopping the harness ends its MCP server and the daemon the server's grandchild became,
/// reparented away from it; a process that is not the session's runs on.
#[tokio::test]
async fn a_stop_ends_what_an_mcp_server_daemonized_and_nothing_else() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("mcp-left");
    let server = dir.join("server.py");
    std::fs::write(&server, SERVER).unwrap();
    let harness = dir.join("agent");
    write_executable(
        &harness,
        &format!(
            "#!/bin/sh\npython3 {} {} </dev/null >/dev/null 2>&1 &\nexec python3 {}\n",
            daemon_env::sh_quote(server.to_string_lossy()),
            daemon_env::sh_quote(dir.to_string_lossy()),
            daemon_env::sh_quote(FAKE)
        ),
    );
    // Everything else on the machine: started by the test, never by the session.
    let mut unrelated = std::process::Command::new("sleep").arg("600").spawn().unwrap();
    let mut launch = spec(&dir, "s-mcp-left");
    launch.program = harness.to_string_lossy().into_owned();
    launch.args.clear();
    let record = link::spawn(&launcher(), &launch).await.expect("spawn host");
    let lock = live_lock(&dir, &record);
    let (owner, _) = connected(&record, 0).await;
    let mut logged = 0;
    request(&owner, 1, "initialize", json!({"protocolVersion": 1})).await;
    read_until(&owner, &mut logged, |e| is_response(e, 1)).await;
    let server_pid = pid_in(&dir.join("server.pid")).await;
    let daemon = pid_in(&dir.join("daemon.pid")).await;
    // The fixture did what a daemonizing helper does: the daemon is under no process of the
    // session any more (launchd's on macOS, the host's as subreaper on Linux).
    let mut reparented = false;
    for _ in 0..200 {
        reparented = ppid(daemon).is_some_and(|p| p == 1 || p == record.host_pid);
        if reparented {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(
        reparented && alive(daemon) && alive(server_pid),
        "the fixture's daemon never ran apart"
    );
    eprintln!(
        "before stop: server {server_pid} (ppid {:?}), daemon {daemon} (ppid {:?}), unrelated {}",
        ppid(server_pid),
        ppid(daemon),
        unrelated.id()
    );

    owner.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&owner, &mut logged, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;

    let deadline = std::time::Instant::now() + Duration::from_secs(10);
    while (alive(daemon) || alive(server_pid)) && std::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let (server_left, daemon_left) = (alive(server_pid), alive(daemon));
    let unrelated_left = alive(unrelated.id());
    eprintln!(
        "after stop: server alive {server_left}, daemon alive {daemon_left}, unrelated alive {unrelated_left}"
    );
    // This test's own processes only.
    for pid in [server_pid, daemon] {
        if alive(pid) {
            // SAFETY: a pid this test's fixture wrote for a process it started.
            unsafe { libc::kill(pid as i32, libc::SIGKILL) };
        }
    }
    let _ = unrelated.kill();
    let _ = unrelated.wait();
    let _ = std::fs::remove_dir_all(&dir);
    assert!(!server_left, "the stopped session's MCP server kept running");
    assert!(!daemon_left, "what the MCP server daemonized outlived the stopped session");
    assert!(unrelated_left, "the stop ended a process that was not the session's");
}
