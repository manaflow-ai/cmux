//! Move to a machine and back, interrupted every way a person or a network can interrupt it
//! (Leo, 2026-12-03: "Make sure move to cloud and back is good and test it as thoroughly as you
//! can cancelling it resuming it in between every which way"). Two real daemons, each the other's
//! ssh peer (the stand-in `ssh` of `session_move.rs`), the real `session move` CLI as the app
//! runs it. The SSH fixture pauses a transfer request or reply so every fault hits a known
//! protocol boundary. Each case then requires, within a bound:
//! - exactly ONE live chat (open on one side, none frozen `moving`, never open on both);
//! - no lost message: the history count is what it was, and a prompt sent after is answered;
//! - the move resumed (the CLI run again) lands, and the chat comes back the same way.
//!
//! The faults are CLI termination (Cancel or app quit), a dropped SSH stream, and a source or
//! target daemon crash and restart. Each case prints `MATRIX|fault|cut|way|...|ms`.
use super::session_move::prompt;
use super::session_move_live::{Side, pair};
use super::*;
use std::process::Stdio;
use std::time::Instant;

#[derive(Clone, Copy, Debug)]
enum Cut {
    BeforeStart,
    Frozen,
    Upload,
    BeforeFinish,
    OnTarget,
}

impl Cut {
    fn gate(self) -> (&'static str, bool) {
        match self {
            Self::BeforeStart => ("initialize", false),
            Self::Frozen => ("_acpmux/transfer_receive", false),
            Self::Upload => ("_acpmux/transfer_write", true),
            Self::BeforeFinish => ("_acpmux/transfer_finish", false),
            Self::OnTarget => ("_acpmux/transfer_finish", true),
        }
    }
}

#[derive(Clone, Copy, Debug)]
enum Fault {
    CliTerm,
    CliKill,
    NetDrop,
    SourceDaemon,
    TargetDaemon,
}

const CUTS: [Cut; 5] =
    [Cut::BeforeStart, Cut::Frozen, Cut::Upload, Cut::BeforeFinish, Cut::OnTarget];

/// How long a cut move has to leave exactly one live chat and nothing "moving".
const SETTLE: Duration = Duration::from_secs(60);

/// `(open, moving)` of the chat on one daemon: a chat it never heard of is neither.
async fn row(rpc: &mut Rpc, id: &str) -> (bool, bool) {
    let info = rpc.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
    let row = &info["rows"][0];
    let known = row["sessionId"] == id;
    (known && row["status"] != "closed" && row["movedTo"].is_null(), known && row["moving"] == true)
}

async fn rows(sides: &[Side; 2], id: &str) -> [(bool, bool); 2] {
    let mut seen = [(false, false); 2];
    for (state, side) in seen.iter_mut().zip(sides) {
        let mut rpc = Rpc::connect(&side.daemon.socket).await;
        *state = row(&mut rpc, id).await;
    }
    seen
}

/// Waits for one live chat and nothing frozen; the time it took.
async fn settle(sides: &[Side; 2], id: &str) -> Result<(usize, Duration), String> {
    let started = Instant::now();
    let settled = tokio::time::timeout(SETTLE, async {
        loop {
            match rows(sides, id).await {
                [(true, false), (false, false)] => return Ok(0),
                [(false, false), (true, false)] => return Ok(1),
                [(true, false), (true, false)] => return Err("the chat is live on both sides"),
                _ => tokio::time::sleep(Duration::from_millis(100)).await,
            }
        }
    })
    .await
    .map_err(|_| format!("no unique live chat with both sides settled within {SETTLE:?}"))?;
    settled.map(|side| (side, started.elapsed())).map_err(str::to_owned)
}

fn move_command(driver: &Side, id: &str) -> tokio::process::Command {
    let mut command = daemon_env::tokio_command(&driver.daemon.home, daemon_env::Agents::Deny);
    command
        .args(["--json", "session", "move", id])
        .env(
            "PATH",
            format!("{}:{}", driver.daemon.home.join("bin").display(), daemon_env::bare_path(&[])),
        )
        .env("ACPMUX_HOME", &driver.daemon.home)
        .env("ACPMUX_SOCKET", &driver.daemon.socket)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    command
}

fn spawn_move(from: &Side, to: &Side, id: &str) -> tokio::process::Child {
    move_command(from, id)
        .args(["--machine", "target", "--cwd"])
        .arg(&to.folder)
        .spawn()
        .expect("start session move")
}

/// Kills the daemon and starts it again on the same home: a crash and a relaunch.
async fn restart(daemon: &mut Daemon) {
    let _ = daemon.child.kill();
    let _ = daemon.child.wait();
    let mut command = daemon_env::command(&daemon.home, daemon_env::Agents::StandIn, &[]);
    command
        .env(
            "PATH",
            format!("{}:{}", daemon.home.join("bin").display(), daemon_env::bare_path(&[])),
        )
        .args(["daemon", "run", "--log", "warn"])
        .env("ACPMUX_HOME", &daemon.home)
        .env("ACPMUX_SOCKET", &daemon.socket)
        .env("ACPMUX_AGENT_HOSTS", "0")
        .env("ACPMUX_LOGIN_ENV", "0")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    daemon.child = command.spawn().expect("restart the daemon");
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        if let Ok(stream) = tokio::net::UnixStream::connect(&daemon.socket).await {
            drop(stream);
            break;
        }
        assert!(Instant::now() < deadline, "the daemon never listened again");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    // Answers only once serving.
    tokio::time::timeout(Duration::from_secs(30), Rpc::connect(&daemon.socket))
        .await
        .expect("the daemon answered again");
}

/// Check every prompt and reply survived, then make sure the live chat can answer again.
async fn healthy(
    sides: &[Side; 2],
    at: usize,
    id: &str,
    history: &mut Vec<String>,
    tag: &str,
) -> Result<(), String> {
    let mut rpc = Rpc::connect(&sides[at].daemon.socket).await;
    let had = rpc.texts(id, "user_message").await;
    if had != *history {
        return Err(format!("history differs: {had:?}, expected {history:?}"));
    }
    let text = format!("after {tag}");
    tokio::time::timeout(
        Duration::from_secs(30),
        rpc.call("session/prompt", prompt(id, &format!("p-{tag}"), &text)),
    )
    .await
    .map_err(|_| format!("the post-move prompt {text:?} never finished"))?;
    history.push(text);
    let expected: Vec<_> = history.iter().map(|text| format!("echo: {text}")).collect();
    let replies = rpc.texts(id, "agent_message_chunk").await;
    if replies != expected {
        return Err(format!("replies differ: {replies:?}, expected {expected:?}"));
    }
    Ok(())
}

async fn finish(child: tokio::process::Child, bound: Duration) -> Result<Value, String> {
    let out = tokio::time::timeout(bound, child.wait_with_output())
        .await
        .map_err(|_| format!("the move CLI ran past {bound:?}"))?
        .map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(format!(
            "the move CLI failed: stdout={} stderr={}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        ));
    }
    let receipt: Value = serde_json::from_slice(&out.stdout).map_err(|e| e.to_string())?;
    if receipt["moves"][0]["moved"] != true {
        return Err(format!("the move did not land: {receipt}"));
    }
    Ok(receipt)
}

/// Interrupt a real move at a request or reply held by the SSH fixture, then retry and pull it back.
async fn case(sides: &mut [Side; 2], a: usize, fault: Fault, cut: Cut) -> Result<String, String> {
    let b = 1 - a;
    let mut here = Rpc::connect(&sides[a].daemon.socket).await;
    let made = here.call("session/new", json!({"cwd": sides[a].folder, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap().to_owned();
    here.call("session/prompt", prompt(&id, "p1", "hi")).await;
    here.call("session/prompt", prompt(&id, "p2", "again")).await;
    let mut history = vec!["hi".to_owned(), "again".to_owned()];

    let gate = tempfile::tempdir().map_err(|e| e.to_string())?;
    let (method, reply) = cut.gate();
    let started = Instant::now();
    let mut child = move_command(&sides[a], &id)
        .args(["--machine", "target", "--cwd"])
        .arg(&sides[b].folder)
        .env("FAKE_SSH_MOVE_GATE", gate.path())
        .env("FAKE_SSH_MOVE_METHOD", method)
        .env("FAKE_SSH_MOVE_AT_REPLY", if reply { "1" } else { "0" })
        .spawn()
        .expect("start interruptible session move");
    let deadline = started + Duration::from_secs(20);
    while !gate.path().join("held").exists() {
        if child.try_wait().map_err(|e| e.to_string())?.is_some() {
            return finish(child, SETTLE)
                .await
                .and(Err(format!("the move ended before reaching {cut:?}")));
        }
        if Instant::now() >= deadline {
            return Err(format!("the move did not reach {cut:?} in 20 s"));
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    let state = rows(sides, &id).await;
    let target_has_chat = matches!(cut, Cut::OnTarget);
    if state[b].0 != target_has_chat || (target_has_chat && !state[a].1) {
        return Err(format!(
            "{cut:?} paused in the wrong state: source {:?}, target {:?}",
            state[a], state[b]
        ));
    }
    let cut_at = started.elapsed();
    let interrupted = Instant::now();
    match fault {
        Fault::CliTerm => {
            let pid = child.id().ok_or("move disappeared at the held boundary")? as i32;
            // SAFETY: pid is the child this case spawned, still held at the gate.
            if unsafe { libc::kill(pid, libc::SIGTERM) } != 0 {
                return Err(std::io::Error::last_os_error().to_string());
            }
        }
        Fault::CliKill => child.start_kill().map_err(|e| e.to_string())?,
        Fault::NetDrop => {
            std::fs::write(gate.path().join("action"), "drop").map_err(|e| e.to_string())?;
        }
        Fault::SourceDaemon | Fault::TargetDaemon => {
            let killed = if matches!(fault, Fault::SourceDaemon) { a } else { b };
            restart(&mut sides[killed].daemon).await;
            std::fs::write(gate.path().join("action"), "release").map_err(|e| e.to_string())?;
        }
    }
    let output = tokio::time::timeout(SETTLE, child.wait_with_output())
        .await
        .map_err(|_| format!("the move CLI still runs {SETTLE:?} after the cut"))?
        .map_err(|e| e.to_string())?;
    let (live, _) = settle(sides, &id).await.map_err(|error| {
        format!("{error}; CLI {}: {}", output.status, String::from_utf8_lossy(&output.stderr))
    })?;
    let settled = interrupted.elapsed();
    let outcome = if live == a { "stayed" } else { "landed" };
    healthy(sides, live, &id, &mut history, "cut").await?;

    let (from, to) = (live, 1 - live);
    let resumed = Instant::now();
    finish(spawn_move(&sides[from], &sides[to], &id), Duration::from_secs(90)).await?;
    let resume = resumed.elapsed();
    let (now, _) = settle(sides, &id).await?;
    if now != to {
        return Err(format!("the resumed move left the chat on side {now}, expected {to}"));
    }
    healthy(sides, to, &id, &mut history, "resumed").await?;

    let backed = Instant::now();
    let back = move_command(&sides[from], &id)
        .args(["--from", "target", "--machine", "local", "--cwd"])
        .arg(&sides[from].folder)
        .spawn()
        .expect("start session move back");
    finish(back, Duration::from_secs(90)).await?;
    let back = backed.elapsed();
    let (now, _) = settle(sides, &id).await?;
    if now != from {
        return Err(format!("the move back left the chat on side {now}, expected {from}"));
    }
    healthy(sides, from, &id, &mut history, "back").await?;
    Ok(format!("{outcome} cut {cut_at:?} settled {settled:?} resume {resume:?} back {back:?}"))
}

async fn matrix(tag: &str, fault: Fault) {
    let logs = tempfile::tempdir().unwrap();
    let mut sides = pair(tag, logs.path()).await;
    let mut failed = Vec::new();
    let only = std::env::var("MOVE_MATRIX_CUT").ok();
    for cut in CUTS {
        if only.as_deref().is_some_and(|only| format!("{cut:?}") != only) {
            continue;
        }
        for from in 0..2 {
            let way = format!("{from}->{}", 1 - from);
            match case(&mut sides, from, fault, cut).await {
                Ok(line) => eprintln!("MATRIX|{fault:?}|{cut:?}|{way}|PASS|{line}"),
                Err(why) => {
                    eprintln!("MATRIX|{fault:?}|{cut:?}|{way}|FAIL|{why}");
                    failed.push(format!("{cut:?} {way}: {why}"));
                }
            }
        }
    }
    assert!(failed.is_empty(), "{fault:?}: {} cases failed:\n{}", failed.len(), failed.join("\n"));
}

#[tokio::test]
async fn a_cancelled_move_ends_with_one_live_chat_and_resumes() {
    matrix("mxt", Fault::CliTerm).await;
}

#[tokio::test]
async fn a_move_whose_app_quit_ends_with_one_live_chat_and_resumes() {
    matrix("mxk", Fault::CliKill).await;
}

#[tokio::test]
async fn a_move_over_a_dropped_network_ends_with_one_live_chat_and_resumes() {
    matrix("mxn", Fault::NetDrop).await;
}

#[tokio::test]
async fn a_move_whose_source_daemon_dies_ends_with_one_live_chat_and_resumes() {
    matrix("mxs", Fault::SourceDaemon).await;
}

#[tokio::test]
async fn a_move_whose_target_daemon_dies_ends_with_one_live_chat_and_resumes() {
    matrix("mxd", Fault::TargetDaemon).await;
}

/// Two moves of one chat at once: the same way twice, and both ways (a move back asked while
/// the move out runs). Whatever each CLI answers, one chat lives and loses nothing.
async fn overlap(tag: &str, opposite: bool, gap: u64) -> Result<String, String> {
    let logs = tempfile::tempdir().unwrap();
    let sides = pair(tag, logs.path()).await;
    let mut here = Rpc::connect(&sides[0].daemon.socket).await;
    let made = here.call("session/new", json!({"cwd": sides[0].folder, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap().to_owned();
    here.call("session/prompt", prompt(&id, "p1", "hi")).await;
    here.call("session/prompt", prompt(&id, "p2", "again")).await;
    let mut history = vec!["hi".to_owned(), "again".to_owned()];
    let started = Instant::now();
    let first = spawn_move(&sides[0], &sides[1], &id);
    tokio::time::sleep(Duration::from_millis(gap)).await;
    let second = if opposite {
        spawn_move(&sides[1], &sides[0], &id)
    } else {
        spawn_move(&sides[0], &sides[1], &id)
    };
    let bound = Duration::from_secs(90);
    let (one, two) = tokio::join!(finish(first, bound), finish(second, bound));
    let said = |r: &Result<Value, String>| if r.is_ok() { "moved" } else { "refused" };
    let (said_one, said_two) = (said(&one), said(&two));
    for r in [&one, &two] {
        if let Err(why) = r {
            if why.contains("ran past") {
                return Err(why.clone());
            }
        }
    }
    let (live, settled) = settle(&sides, &id).await?;
    healthy(&sides, live, &id, &mut history, "overlap").await?;
    // Usable after: it moves again, to the other side.
    finish(spawn_move(&sides[live], &sides[1 - live], &id), bound).await?;
    let (now, _) = settle(&sides, &id).await?;
    if now == live {
        return Err("the move after the overlap did not leave".into());
    }
    healthy(&sides, now, &id, &mut history, "after").await?;
    Ok(format!(
        "first {said_one} second {said_two} on side {live} settled {settled:?} total {:?}",
        started.elapsed()
    ))
}

#[tokio::test]
async fn a_move_asked_twice_or_in_both_ways_at_once_leaves_one_live_chat() {
    let mut failed = Vec::new();
    for (n, (opposite, gap)) in
        [(false, 0), (false, 150), (false, 600), (true, 0), (true, 150), (true, 600), (true, 1500)]
            .into_iter()
            .enumerate()
    {
        let way = if opposite { "opposite" } else { "same" };
        match overlap(&format!("mxo{n}"), opposite, gap).await {
            Ok(line) => eprintln!("MATRIX|Overlap|{way} +{gap}ms|PASS|{line}"),
            Err(why) => {
                eprintln!("MATRIX|Overlap|{way} +{gap}ms|FAIL|{why}");
                failed.push(format!("{way} +{gap}ms: {why}"));
            }
        }
    }
    assert!(failed.is_empty(), "{} overlap cases failed:\n{}", failed.len(), failed.join("\n"));
}
