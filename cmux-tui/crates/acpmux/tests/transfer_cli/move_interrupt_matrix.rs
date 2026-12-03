//! Move to a machine and back, interrupted every way a person or a network can interrupt it
//! (Leo, 2026-12-03: "Make sure move to cloud and back is good and test it as thoroughly as you
//! can cancelling it resuming it in between every which way"). Two real daemons, each the other's
//! ssh peer (the stand-in `ssh` of `session_move.rs`), the real `session move` CLI as the app
//! runs it. Each case cuts one move at a point (after a delay, once the source froze the chat,
//! once the target holds it), then requires, within a bound:
//! - exactly ONE live chat (open on one side, none frozen `moving`, never open on both);
//! - no lost message: the history count is what it was, and a prompt sent after is answered;
//! - the move resumed (the CLI run again) lands, and the chat comes back the same way.
//!
//! The faults: the CLI ended (SIGTERM, SIGKILL: the app's Cancel or quit), the CLI and its ssh
//! forwards killed together (a dropped network), the source daemon killed and restarted, the
//! target daemon killed and restarted. Each case prints `MATRIX|fault|cut|way|...|ms`.
use super::session_move::prompt;
use super::session_move_live::{Side, pair};
use super::*;
use std::process::Stdio;
use std::time::Instant;

#[derive(Clone, Copy, Debug)]
enum Cut {
    /// This many ms after the CLI started.
    After(u64),
    /// The source holds the chat frozen: the move is past its bulk copy.
    Frozen,
    /// The target holds the chat, the source has not committed.
    OnTarget,
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum Fault {
    CliTerm,
    CliKill,
    NetDrop,
    SourceDaemon,
    TargetDaemon,
}

const CUTS: [Cut; 9] = [
    Cut::After(0),
    Cut::After(25),
    Cut::After(75),
    Cut::After(150),
    Cut::After(300),
    Cut::After(600),
    Cut::Frozen,
    Cut::OnTarget,
    Cut::After(1500),
];

/// How long a cut move has to leave exactly one live chat and nothing "moving".
const SETTLE: Duration = Duration::from_secs(60);

/// `(open, moving)` of the chat on one daemon: a chat it never heard of is neither.
async fn row(rpc: &mut Rpc, id: &str) -> (bool, bool) {
    let info = rpc.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
    let row = &info["rows"][0];
    let known = row["sessionId"] == id;
    (
        known && row["status"] != "closed" && row["movedTo"].is_null(),
        known && row["moving"] == true,
    )
}

/// Where the chat lives now: the one side that holds it open and not frozen.
async fn live_side(sides: &[Side; 2], id: &str) -> Result<Option<usize>, String> {
    let mut seen = Vec::new();
    for side in sides {
        let mut rpc = Rpc::connect(&side.daemon.socket).await;
        seen.push(row(&mut rpc, id).await);
    }
    if seen.iter().any(|(_, moving)| *moving) {
        return Ok(None);
    }
    let live: Vec<usize> = (0..2).filter(|n| seen[*n].0).collect();
    match live[..] {
        [one] => Ok(Some(one)),
        [] => Ok(None),
        _ => Err(format!("the chat is live on both sides: {seen:?}")),
    }
}

/// Waits for one live chat and nothing frozen; the time it took.
async fn settle(sides: &[Side; 2], id: &str) -> Result<(usize, Duration), String> {
    let started = Instant::now();
    loop {
        if let Some(side) = live_side(sides, id).await? {
            return Ok((side, started.elapsed()));
        }
        if started.elapsed() > SETTLE {
            let mut rows = Vec::new();
            for side in sides {
                let mut rpc = Rpc::connect(&side.daemon.socket).await;
                let info = rpc.call("_acpmux/info", json!({"sessionIds": [id], "row": true})).await;
                let r = &info["rows"][0];
                rows.push(json!({"id": r["sessionId"], "status": r["status"], "moving": r["moving"],
                    "movedTo": r["movedTo"], "lane": r["lane"]["state"], "events": r["eventCount"],
                    "residency": r["residency"]["resident"], "hidden": r["hidden"], "keys": r.as_object().map(|o| o.keys().filter(|k| k.contains("mov") || k.contains("rans") || k.contains("park") || k.contains("clos")).cloned().collect::<Vec<_>>())}));
            }
            return Err(format!(
                "no live chat {SETTLE:?} after the cut (lost or stuck moving); rows {}",
                Value::Array(rows)
            ));
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

fn spawn_move(from: &Side, to: &Side, id: &str) -> tokio::process::Child {
    let mut command = daemon_env::tokio_command(&from.daemon.home, daemon_env::Agents::Deny);
    command
        .args(["--json", "session", "move", id, "--machine", "target", "--cwd"])
        .arg(&to.folder)
        .env(
            "PATH",
            format!("{}:{}", from.daemon.home.join("bin").display(), daemon_env::bare_path(&[])),
        )
        .env("ACPMUX_HOME", &from.daemon.home)
        .env("ACPMUX_SOCKET", &from.daemon.socket)
        .process_group(0)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    command.spawn().expect("start session move")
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

/// A prompt after the move is answered, and the history is what it was plus that prompt.
async fn healthy(sides: &[Side; 2], at: usize, id: &str, want: &mut usize, tag: &str) -> Result<(), String> {
    let mut rpc = Rpc::connect(&sides[at].daemon.socket).await;
    let had = rpc.texts(id, "user_message").await;
    if had.len() != *want {
        return Err(format!("history {} prompts, was {}: {had:?}", had.len(), want));
    }
    let text = format!("after {tag}");
    tokio::time::timeout(
        Duration::from_secs(30),
        rpc.call("session/prompt", prompt(id, &format!("p-{tag}"), &text)),
    )
    .await
    .map_err(|_| format!("the post-move prompt {text:?} never finished"))?;
    *want += 1;
    let replies = rpc.texts(id, "agent_message_chunk").await;
    if !replies.iter().any(|r| *r == format!("echo: {text}")) {
        return Err(format!("the post-move prompt was not answered: {replies:?}"));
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

/// A chat with `2` prompts on side `n % 2`, its move to the other side cut by `fault` at `cut`.
async fn case(sides: &mut [Side; 2], n: usize, fault: Fault, cut: Cut) -> Result<String, String> {
    let (a, b) = (n % 2, 1 - n % 2);
    let mut here = Rpc::connect(&sides[a].daemon.socket).await;
    let made = here.call("session/new", json!({"cwd": sides[a].folder, "mcpServers": []})).await;
    let id = made["sessionId"].as_str().unwrap().to_owned();
    here.call("session/prompt", prompt(&id, "p1", "hi")).await;
    here.call("session/prompt", prompt(&id, "p2", "again")).await;
    let mut want = 2;
    let mut there = Rpc::connect(&sides[b].daemon.socket).await;

    let mut child = spawn_move(&sides[a], &sides[b], &id);
    let pid = child.id().unwrap() as i32;
    let started = Instant::now();
    let mut fired = "at";
    match cut {
        Cut::After(ms) => tokio::time::sleep(Duration::from_millis(ms)).await,
        Cut::Frozen | Cut::OnTarget => {
            // The move may be done before the point: then nothing is cut, and it must still hold.
            loop {
                let (src_moving, on_target) = (row(&mut here, &id).await.1, row(&mut there, &id).await.0);
                if (matches!(cut, Cut::Frozen) && src_moving) || (matches!(cut, Cut::OnTarget) && on_target) {
                    break;
                }
                if child.try_wait().unwrap().is_some() {
                    fired = "past";
                    break;
                }
                if started.elapsed() > Duration::from_secs(30) {
                    return Err("the move never reached the cut point in 30 s".into());
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        }
    }
    let cut_at = started.elapsed();
    // SAFETY: signals to the process (group) this test started.
    unsafe {
        match fault {
            Fault::CliTerm => drop(libc::kill(pid, libc::SIGTERM)),
            Fault::CliKill => drop(libc::kill(pid, libc::SIGKILL)),
            Fault::NetDrop => drop(libc::killpg(pid, libc::SIGKILL)),
            _ => {}
        }
    }
    drop((here, there));
    match fault {
        Fault::SourceDaemon => restart(&mut sides[a].daemon).await,
        Fault::TargetDaemon => restart(&mut sides[b].daemon).await,
        _ => {}
    }
    // The CLI ends (cut, or on its own when its daemon went): bounded.
    let ended = tokio::time::timeout(Duration::from_secs(60), child.wait()).await;
    if ended.is_err() {
        return Err("the move CLI still runs 60 s after the cut".into());
    }
    drop(child);

    let (live, settled) = settle(sides, &id).await?;
    let outcome = if live == a { "stayed" } else { "landed" };
    healthy(sides, live, &id, &mut want, "cut").await?;

    // Resume: the move again, from where the chat is, to the other side.
    let (from, to) = (live, 1 - live);
    let resumed = Instant::now();
    finish(spawn_move(&sides[from], &sides[to], &id), Duration::from_secs(90)).await?;
    let resume = resumed.elapsed();
    let (now, _) = settle(sides, &id).await?;
    if now != to {
        return Err(format!("the resumed move left the chat on side {now}, not {to}"));
    }
    healthy(sides, to, &id, &mut want, "resumed").await?;
    // And back: the round trip.
    let backed = Instant::now();
    finish(spawn_move(&sides[to], &sides[from], &id), Duration::from_secs(90)).await?;
    let back = backed.elapsed();
    let (now, _) = settle(sides, &id).await?;
    if now != from {
        return Err(format!("the move back left the chat on side {now}, not {from}"));
    }
    healthy(sides, from, &id, &mut want, "back").await?;
    Ok(format!(
        "{outcome} cut {fired} {cut_at:?} settled {settled:?} resume {resume:?} back {back:?}"
    ))
}

async fn matrix(tag: &str, fault: Fault) {
    let logs = tempfile::tempdir().unwrap();
    let mut sides = pair(tag, logs.path()).await;
    let mut failed = Vec::new();
    let only = std::env::var("MOVE_MATRIX_CUT").ok();
    for (n, cut) in CUTS.into_iter().enumerate() {
        if only.as_deref().is_some_and(|only| !format!("{cut:?}").contains(only)) {
            continue;
        }
        match case(&mut sides, n, fault, cut).await {
            Ok(line) => eprintln!("MATRIX|{fault:?}|{cut:?}|{n}|PASS|{line}"),
            Err(why) => {
                eprintln!("MATRIX|{fault:?}|{cut:?}|{n}|FAIL|{why}");
                failed.push(format!("{cut:?}: {why}"));
            }
        }
    }
    assert!(failed.is_empty(), "{fault:?}: {} of {} cases failed:\n{}", failed.len(), CUTS.len(), failed.join("\n"));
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
    let mut want = 2;
    let started = Instant::now();
    let first = spawn_move(&sides[0], &sides[1], &id);
    tokio::time::sleep(Duration::from_millis(gap)).await;
    let second = if opposite {
        spawn_move(&sides[1], &sides[0], &id)
    } else {
        spawn_move(&sides[0], &sides[1], &id)
    };
    let bound = Duration::from_secs(90);
    let (one, two) = (finish(first, bound).await, finish(second, bound).await);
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
    healthy(&sides, live, &id, &mut want, "overlap").await?;
    // Usable after: it moves again, to the other side.
    finish(spawn_move(&sides[live], &sides[1 - live], &id), bound).await?;
    let (now, _) = settle(&sides, &id).await?;
    if now == live {
        return Err("the move after the overlap did not leave".into());
    }
    healthy(&sides, now, &id, &mut want, "after").await?;
    Ok(format!("first {said_one} second {said_two} on side {live} settled {settled:?} total {:?}", started.elapsed()))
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
