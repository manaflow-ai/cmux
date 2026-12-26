//! What an agent leaves running when it ends, and that it ends when it is idle.

use super::*;

/// Asks the agent of `session` to put a program in the background (`what`, a word of
/// `fake_agent.py`): its pid and the agent's.
async fn leave(
    daemon: &Daemon,
    rpc: &mut Rpc,
    session: &str,
    what: &str,
    name: &str,
) -> (i64, i64) {
    let out = daemon.home.join(name);
    let text = format!("{what}: {}", out.display());
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]});
    rpc.call("session/prompt", prompt).await;
    let ids = std::fs::read_to_string(&out).unwrap();
    let ids: Vec<i64> = ids.split_whitespace().map(|id| id.parse().unwrap()).collect();
    assert!(alive(ids[0]), "the program of {name} never ran");
    (ids[0], ids[1])
}

/// Ends these programs when a test ends, however it ends.
struct Ends(Vec<i64>);

impl Drop for Ends {
    fn drop(&mut self) {
        for pid in &self.0 {
            // SAFETY: this test's agents started them.
            unsafe { libc::kill(*pid as i32, libc::SIGKILL) };
        }
    }
}

const HOSTS: &str = "ACPMUX_AGENT_HOSTS";

/// A program an agent's shell put in the background has no parent left that leads to the agent.
/// Closing the chat ends it, with an agent host or without one, and leaves the program of another
/// chat running.
#[tokio::test]
async fn closing_a_chat_ends_what_its_agent_put_in_the_background() {
    for (tag, hosts) in [("bgdirect", "0"), ("bghosted", "1")] {
        let fake = json!({"argv": ["python3", FAKE]});
        let (daemon, mut rpc) = proven_daemon(tag, fake, &[(HOSTS, hosts)]).await;
        let (closed, other) = (new_session(&daemon).await, new_session(&daemon).await);
        let (one, _) = leave(&daemon, &mut rpc, &closed, "leave-running", "one").await;
        let (two, _) = leave(&daemon, &mut rpc, &other, "leave-running", "two").await;
        let _ends = Ends(vec![one, two]);
        rpc.call("_acpmux/kill", json!({"sessionId": closed, "purge": false})).await;
        assert!(gone_within(one, Duration::from_secs(10)), "{tag}: a closed chat's program ran on");
        assert!(alive(two), "{tag}: closing one chat ended another chat's program");
        rpc.call("_acpmux/kill", json!({"sessionId": other, "purge": true})).await;
        assert!(
            gone_within(two, Duration::from_secs(10)),
            "{tag}: a deleted chat's program ran on"
        );
    }
}

/// An agent's `cmux` call can be the first to start the owner that then holds a person's
/// terminals. It still carries the chat's mark, and the end of the chat is not its end.
#[tokio::test]
async fn closing_a_chat_leaves_the_cmux_its_agent_started_first() {
    let fake = json!({"argv": ["python3", FAKE]});
    let (daemon, mut rpc) = proven_daemon("bgowner", fake, &[(HOSTS, "0")]).await;
    let session = new_session(&daemon).await;
    let (owner, _) = leave(&daemon, &mut rpc, &session, "leave-owner", "owner").await;
    let (program, _) = leave(&daemon, &mut rpc, &session, "leave-running", "program").await;
    let _ends = Ends(vec![owner, program]);
    rpc.call("_acpmux/kill", json!({"sessionId": session, "purge": false})).await;
    assert!(gone_within(program, Duration::from_secs(10)), "the closed chat's program ran on");
    // It ends by itself when the program under it does.
    assert!(!gone_within(owner, Duration::from_secs(2)), "the owner ended with the chat");
}

/// An agent that goes while its chat stays open: by itself, or because the chat is idle. Without a
/// host what it left runs on, through the next message too, and ends when the chat is closed,
/// although another agent runs then. With a host it ends with that agent.
#[tokio::test]
async fn what_an_agent_left_runs_on_while_its_chat_is_open() {
    for (tag, hosts, idle) in [
        ("exdirect", "0", false),
        ("exhosted", "1", false),
        ("padirect", "0", true),
        ("pahosted", "1", true),
    ] {
        let fake = json!({"argv": ["python3", FAKE]});
        let mut env = vec![(HOSTS, hosts)];
        env.extend(idle.then_some(IDLE_1S[0]));
        let (daemon, mut rpc) = proven_daemon(tag, fake, &env).await;
        let session = new_session(&daemon).await;
        let (program, agent) = leave(&daemon, &mut rpc, &session, "leave-running", "left").await;
        let _ends = Ends(vec![program]);
        if !idle {
            // SAFETY: this test's daemon started the agent.
            unsafe { libc::kill(agent as i32, libc::SIGKILL) };
        }
        assert!(gone_within(agent, Duration::from_secs(20)), "{tag}: the agent kept running");
        if hosts == "1" {
            let gone = gone_within(program, Duration::from_secs(10));
            assert!(gone, "{tag}: a hosted agent's program ran on");
        }
        let text = json!([{"type": "text", "text": "the next message"}]);
        let reply = rpc.call("session/prompt", json!({"sessionId": session, "prompt": text})).await;
        assert_eq!(reply["stopReason"], "end_turn", "{tag}: {reply}");
        if hosts == "0" {
            assert!(!gone_within(program, Duration::from_secs(1)), "{tag}: the program ended");
            rpc.call("_acpmux/kill", json!({"sessionId": session, "purge": false})).await;
            let gone = gone_within(program, Duration::from_secs(10));
            assert!(gone, "{tag}: a closed chat's earlier program ran on");
        }
    }
}

/// The idle harness exit terminates an unused hosted session's agent and its host, and the session
/// resumes on its next prompt.
#[tokio::test]
async fn an_idle_hosted_agent_is_terminated_and_the_session_resumes() {
    let daemon = Daemon::with_env("idle", "approve-all", IDLE_1S);
    let session = new_session(&daemon).await;
    let record = daemon.host_record(&session);
    let harness_pid = record["harness_pid"].as_i64().unwrap();
    let host_pid = record["host_pid"].as_i64().unwrap();
    assert!(gone_within(harness_pid, Duration::from_secs(20)), "the idle agent kept running");
    // The agent host ends with it, inside the same idle bound, and leaves no record behind.
    assert!(gone_within(host_pid, Duration::from_secs(20)), "the idle agent host kept running");
    let host_file = daemon.home.join("hosts").join(format!("{session}.json"));
    let deadline = std::time::Instant::now() + Duration::from_secs(20);
    while host_file.exists() && std::time::Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(50));
    }
    assert!(!host_file.exists(), "the ended agent host left its record");
    let mut rpc = daemon.rpc().await;
    let reply = rpc
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "after idle"}]}),
        )
        .await;
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    let events = daemon.events(&session);
    assert!(events.iter().any(|e| e["kind"] == "resumed"), "the session did not resume");
}

#[tokio::test]
async fn mark_probe_close() {
    let fake = json!({"argv": ["python3", FAKE]});
    let (daemon, mut rpc) = proven_daemon("probe", fake, &[(HOSTS, "0")]).await;
    let session = new_session(&daemon).await;
    let (one, agent) = leave(&daemon, &mut rpc, &session, "leave-running", "one").await;
    let _ends = Ends(vec![one]);
    let show = |pid: i64| {
        let o = std::process::Command::new("ps")
            .args(["-Eww", "-o", "uid=,pid=,ppid=,command=", "-p", &pid.to_string()])
            .output()
            .unwrap();
        let s = String::from_utf8_lossy(&o.stdout).into_owned();
        s.split_whitespace()
            .filter(|w| !w.contains('=') || w.contains("ACPMUX_SESSION"))
            .collect::<Vec<_>>()
            .join(" ")
    };
    let before = (show(one), show(agent));
    let at = std::time::Instant::now();
    rpc.call("_acpmux/kill", json!({"sessionId": session, "purge": false})).await;
    let answered = at.elapsed();
    let gone = gone_within(one, Duration::from_secs(30));
    let mut log = String::new();
    for e in std::fs::read_dir(&daemon.home).unwrap().flatten() {
        let Ok(s) = std::fs::read_to_string(e.path()) else { continue };
        for l in s.lines().filter(|l| l.contains("background")) {
            log.push_str(&format!("{:?}: {l}\n", e.file_name()));
        }
    }
    panic!(
        "PROBE gone {gone} after {:?}, answered {answered:?}\nprogram {}\nagent {}\nlog:\n{log}",
        at.elapsed(),
        before.0,
        before.1
    );
}
