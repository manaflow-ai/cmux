//! Pooled Codex chats under real agent hosts (`src/codex_pool.rs`, `src/codex_pool_start.rs`).
//!
//! Each host starts its harness, the relay `acpmux codex-link`, with a mark of its own
//! (`HOST_MARK`), and ends everything under it, by parent, when its chat ends. Two chats that
//! differ only in their hosts share one Codex app-server, and the chat whose relay started that
//! server can end without taking it from the other: the keeper is no process under its host and
//! carries no host's mark.

use super::*;

const FAKE_CODEX: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_codex_pool_server.py");

/// A chat whose harness is the relay to the shared app-server of the fake Codex, as the daemon
/// starts a pooled Codex chat. The relay is the binary the host launcher runs, started by the
/// host with the hermetic `SpawnSpec.env`.
fn pooled(dir: &Path, session: &str) -> SpawnSpec {
    let mut launch = spec(dir, session);
    launch.program = launcher().exe.to_string_lossy().into_owned();
    launch.args = ["codex-link", "--", FAKE_CODEX, "app-server"].map(String::from).to_vec();
    let own = |path: &str| dir.join(path).display().to_string();
    launch.env.extend([
        ("ACPMUX_HOME".to_owned(), own("p")),
        ("FAKE_POOL_LOG".to_owned(), own("pool.log")),
        ("ACPMUX_SESSION_ID".to_owned(), session.to_owned()),
        ("ACPMUX_CODEX_POOL_THREAD_ENV".to_owned(), "ACPMUX_SESSION_ID".to_owned()),
        // A server a failed run left behind ends on its own soon.
        ("ACPMUX_CODEX_POOL_SERVER_IDLE_SECS".to_owned(), "60".to_owned()),
    ]);
    launch
}

/// The answer `read_until` stopped at.
fn answer(read: Vec<(u64, Entry)>) -> Value {
    match read.into_iter().last() {
        Some((_, Entry::In { msg })) => msg,
        other => panic!("no answer: {other:?}"),
    }
}

/// `pid`'s parent, its parent and so on up to the system's, from `ps`: what a host that ends
/// the processes under it by parent finds `pid` by.
fn ancestors(pid: i64) -> Vec<i64> {
    let parent_of = |pid: i64| -> Option<i64> {
        let out =
            std::process::Command::new("ps").args(["-o", "ppid=", "-p", &pid.to_string()]).output();
        String::from_utf8_lossy(&out.ok()?.stdout).trim().parse().ok()
    };
    let mut up = Vec::new();
    let mut at = pid;
    while let Some(parent) = parent_of(at).filter(|p| *p > 1 && !up.contains(p)) {
        up.push(parent);
        at = parent;
    }
    up
}

fn runs(pid: i64) -> bool {
    // SAFETY: signal 0 sends nothing; it only asks whether the process exists.
    unsafe { libc::kill(pid as i32, 0) == 0 }
}

#[tokio::test]
async fn ending_the_chat_that_started_the_shared_codex_server_leaves_it_to_the_others() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("pool");
    let first = link::spawn(&launcher(), &pooled(&dir, "s-pool-a")).await.expect("spawn host");
    let first_lock = live_lock(&dir, &first);
    let (a, _) = connected(&first, 0).await;
    let mut a_logged = 0;
    request(&a, 1, "initialize", json!({"clientInfo": {"name": "t", "version": "1"}})).await;
    let init_a = answer(read_until(&a, &mut a_logged, |e| is_response(e, 1)).await);
    assert_eq!(init_a["result"]["mode"], "shared", "{init_a}");
    let server = init_a["result"]["pid"].as_i64().unwrap();
    let keeper = init_a["result"]["keeper"].as_i64().unwrap();

    let second = link::spawn(&launcher(), &pooled(&dir, "s-pool-b")).await.expect("spawn host");
    let second_lock = live_lock(&dir, &second);
    let (b, _) = connected(&second, 0).await;
    let mut b_logged = 0;
    request(&b, 1, "initialize", json!({"clientInfo": {"name": "t", "version": "1"}})).await;
    let init_b = answer(read_until(&b, &mut b_logged, |e| is_response(e, 1)).await);

    // Two hosts, two marks, one server, which carries neither.
    assert_ne!(first.start_nonce, second.start_nonce);
    assert_eq!(init_b["result"]["pid"].as_i64(), Some(server), "{init_b}");
    let server_env = &init_a["result"]["env"];
    assert!(server_env["ACPMUX_HOME"].is_string(), "the fake Codex reports its env: {init_a}");
    assert!(server_env.get(agent_host::HOST_MARK).is_none(), "{server_env}");
    // Chat B's commands carry chat B's host's mark: its thread's env.
    request(&b, 2, "thread/start", json!({"cwd": dir})).await;
    let started = answer(read_until(&b, &mut b_logged, |e| is_response(e, 2)).await);
    let thread = started["result"]["thread"]["id"].as_str().expect("a thread").to_owned();
    let log = || -> Vec<Value> {
        std::fs::read_to_string(dir.join("pool.log"))
            .unwrap_or_default()
            .lines()
            .filter_map(|l| serde_json::from_str(l).ok())
            .collect()
    };
    let lines = log();
    let sent = lines.iter().find(|l| l["msg"]["method"] == "thread/start").expect("a start");
    assert_eq!(
        sent["msg"]["params"]["config"]["shell_environment_policy"]["set"][agent_host::HOST_MARK],
        json!(second.start_nonce),
        "{sent}"
    );
    // The keeper and the server are under neither host: a host ends what runs under it.
    assert!(runs(keeper) && runs(server), "{init_a}");
    for pid in [keeper, server] {
        let up = ancestors(pid);
        for record in [&first, &second] {
            assert!(!up.contains(&i64::from(record.host_pid)), "{pid} runs under a host: {up:?}");
        }
    }

    // Chat A, whose relay started the server, ends: its host ends its harness and what still
    // runs under it.
    a.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&a, &mut a_logged, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(first_lock).await;

    // The server and its keeper run on, and chat B's next turn is on that same server.
    assert!(runs(keeper), "ending chat A ended the shared server's keeper");
    assert!(runs(server), "ending chat A ended the shared server");
    request(&b, 3, "turn/start", json!({"threadId": thread, "input": []})).await;
    let done = |e: &Entry| matches!(e, Entry::In { msg } if msg["method"] == "turn/completed");
    let turn = answer(read_until(&b, &mut b_logged, done).await);
    assert_eq!(turn["params"]["turn"]["status"], "completed", "{turn}");
    let servers: std::collections::BTreeSet<i64> =
        log().iter().filter_map(|l| l["pid"].as_i64()).collect();
    assert_eq!(
        servers,
        std::collections::BTreeSet::from([server]),
        "chat B was moved to another server"
    );

    b.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&b, &mut b_logged, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(second_lock).await;
    // SAFETY: this test's own keeper, which ends its server.
    unsafe { libc::kill(keeper as i32, libc::SIGTERM) };
    let _ = std::fs::remove_dir_all(&dir);
}

/// A suspended relay may have no readable output even after the separate
/// server has started a command. It cannot fence an interrupt by our cursor.
#[tokio::test]
async fn a_text_interrupt_never_waits_in_a_paused_codex_relay() {
    let _env = crate::env_guard::read().await;
    let dir = scratch("paused-pool");
    let record =
        link::spawn(&launcher(), &pooled(&dir, "s-paused-pool")).await.expect("spawn host");
    let lock = live_lock(&dir, &record);
    let (relay, _) = connected(&record, 0).await;
    let mut h = 0;
    request(&relay, 1, "initialize", json!({"clientInfo": {"name": "t", "version": "1"}})).await;
    let init = answer(read_until(&relay, &mut h, |e| is_response(e, 1)).await);
    assert_eq!(init["result"]["mode"], "shared", "{init}");
    let keeper = init["result"]["keeper"].as_i64().unwrap();
    request(&relay, 2, "thread/start", json!({"cwd": dir})).await;
    let started = answer(read_until(&relay, &mut h, |e| is_response(e, 2)).await);
    let thread = &started["result"]["thread"]["id"];
    request(&relay, 3, "turn/start", json!({"threadId":thread,"input":[{"text":"STALL-91"}]}))
        .await;
    let start = answer(read_until(&relay, &mut h, |e| is_response(e, 3)).await);
    read_until(
        &relay,
        &mut h,
        |e| matches!(e, Entry::In { msg } if msg["method"] == "item/started"),
    )
    .await;
    let pid = record.harness_pid.unwrap() as i32;
    // SAFETY: only this test's relay, always resumed before checking the result.
    assert_eq!(unsafe { libc::kill(pid, libc::SIGSTOP) }, 0);
    let delivered = relay
        .interrupt_text(
            thread.as_str().unwrap().into(),
            start["result"]["turn"]["id"].as_str().unwrap().into(),
            h,
            Duration::from_millis(500),
        )
        .await;
    // SAFETY: undo the stop of our relay.
    assert_eq!(unsafe { libc::kill(pid, libc::SIGCONT) }, 0);
    request(&relay, 4, "thread/loaded/list", json!({})).await;
    read_until(&relay, &mut h, |e| is_response(e, 4)).await;
    relay.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&relay, &mut h, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    // SAFETY: this test's own keeper, which ends its server.
    unsafe { libc::kill(keeper as i32, libc::SIGTERM) };
    let log = std::fs::read_to_string(dir.join("pool.log")).unwrap();
    let _ = std::fs::remove_dir_all(&dir);
    assert!(!delivered.unwrap(), "accepted a write to a suspended relay: {log}");
    assert!(!log.contains("turn/interrupt") && !log.contains("session/cancel"), "{log}");
}
