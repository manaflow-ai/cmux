//! Conditional text interruption across host pipes, retries and adoption.

use super::*;

#[tokio::test]
async fn a_text_interrupt_compares_the_hosts_latest_entry_even_when_the_reader_is_behind() {
    let _env = crate::env_guard::read().await;
    let scratch = daemon_env::Scratch::new("yi");
    let dir = scratch.path().to_path_buf();
    let record = link::spawn(&launcher(), &spec(&dir, "s-interrupt")).await.expect("spawn host");
    let lock = live_lock(&dir, &record);
    let (first, adopted) = connected(&record, 0).await;
    assert_eq!(adopted.last_h, 0);
    let mut logged = 0;
    request(&first, 1, "initialize", json!({"protocolVersion": 1})).await;
    read_until(&first, &mut logged, |e| is_response(e, 1)).await;
    request(&first, 2, "session/new", json!({"cwd": dir, "mcpServers": []})).await;
    let new = read_until(&first, &mut logged, |e| is_response(e, 2)).await;
    let Entry::In { msg } = &new.last().unwrap().1 else { unreachable!() };
    let sid = msg["result"]["sessionId"].as_str().unwrap().to_owned();

    let gate = dir.join("gate");
    make_fifo(&gate);
    let prompt = json!({"sessionId":sid, "prompt":[{"type":"text","text":format!("tool-then-cancel: {}",gate.display())}]});
    request(&first, 3, "session/prompt", prompt).await;
    read_until(
        &first,
        &mut logged,
        |e| matches!(e,Entry::Tap{msg,..} if msg["method"]=="session/prompt"),
    )
    .await;
    let budget = Duration::from_secs(4);
    // The host numbered the tool. Its update is still buffered in
    // Link.entries and no daemon-side tool tracker has seen it.
    tokio::time::timeout(budget, async {
        while first.replay_end_within(budget).await.unwrap() <= logged {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    assert!(!first.interrupt_text(sid.clone(), "test-turn".into(), logged, budget).await.unwrap());
    read_until(
        &first,
        &mut logged,
        |e| matches!(e,Entry::In{msg} if msg["params"]["update"]["toolCallId"]=="tc-1"),
    )
    .await;
    tokio::fs::write(&gate, b"done").await.unwrap();
    read_until(&first, &mut logged, |e| chunk_text(e).as_deref() == Some("running")).await;
    assert!(first.interrupt_text(sid.clone(), "test-turn".into(), logged, budget).await.unwrap());
    // Do not read the echo back before retrying the same observation.
    assert!(!first.interrupt_text(sid, "test-turn".into(), logged, budget).await.unwrap());
    let end = read_until(&first, &mut logged, |e| is_response(e, 3)).await;
    assert_eq!(
        end.iter()
            .filter(|(_, e)| matches!(e, Entry::Tap{msg,..} if msg["method"]=="session/cancel" && msg["params"]["_meta"]["acpmux"]["yieldedTurn"]=="test-turn"))
            .count(),
        1
    );
    let Entry::In { msg } = &end.last().unwrap().1 else { unreachable!() };
    assert_eq!(msg["result"]["stopReason"], "cancelled");
    first.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&first, &mut logged, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
}

#[tokio::test]
async fn a_text_interrupt_cannot_wait_behind_unwritten_input_without_a_fence() {
    let _env = crate::env_guard::read().await;
    let scratch = daemon_env::Scratch::new("yi");
    let dir = scratch.path().to_path_buf();
    let record = link::spawn(&launcher(), &never_reader(&dir, "s-paused")).await.unwrap();
    let lock = live_lock(&dir, &record);
    let (link, _) = connected(&record, 0).await;
    let mut logged = 0;
    link.line(big_line()).await.unwrap();
    read_until(&link, &mut logged, |e| matches!(e,Entry::Tap{msg,..} if msg["method"]=="note"))
        .await;
    let accepted = link
        .interrupt_text("s-paused".into(), "paused".into(), logged, Duration::from_secs(3))
        .await
        .unwrap();
    link.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&link, &mut logged, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    assert!(!accepted, "the writer cannot flush a prior line");
}

/// The previous frame fitted exactly. No frame is queued, but a new
/// interrupt must never wait until some unrelated later step drains it.
#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_text_interrupt_does_not_queue_on_an_already_full_pipe() {
    let _env = crate::env_guard::read().await;
    let scratch = daemon_env::Scratch::new("yi");
    let dir = scratch.path().to_path_buf();
    let mut launch = never_reader(&dir, "s-full");
    let script = dir.join("agent-full");
    write_executable(
        &script,
        r#"#!/usr/bin/env python3
import fcntl, os, time
writer = os.open("/proc/self/fd/0", os.O_WRONLY | os.O_NONBLOCK)
size = fcntl.fcntl(0, fcntl.F_GETPIPE_SZ)
assert os.write(writer, b"x" * size) == size
print('{"jsonrpc":"2.0","method":"full","params":{}}',flush=True)
time.sleep(60)
"#,
    );
    launch.program = script.to_string_lossy().into_owned();
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let (link, _) = connected(&record, 0).await;
    let mut logged = 0;
    read_until(&link, &mut logged, |e| matches!(e,Entry::In{msg,..} if msg["method"]=="full"))
        .await;
    let accepted = link
        .interrupt_text("s-full".into(), "full".into(), logged, Duration::from_secs(3))
        .await
        .unwrap();
    link.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&link, &mut logged, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    assert!(!accepted, "a delayed write would interrupt the wrong step");
}

/// The second line need not have an h yet. A single short pipe write
/// can put both it and a preceding chunk into the stdout reader at once.
async fn interrupt_with_unread_output(ack: bool, partial: bool) {
    let scratch = daemon_env::Scratch::new("yi");
    let dir = scratch.path().to_path_buf();
    let mut launch = spec(&dir, "s-buffered");
    launch.buffer_cap = 128;
    launch.program = "python3".into();
    launch.args = vec!["-c".into(), r#"
import os,sys,json
def line(update):
    return json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-buffered","update":update}}).encode()+b"\n"
text=line({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"t"*1024}})
tool=line({"sessionUpdate":"tool_call","status":"in_progress","toolCallId":"work"})
batch=text+(tool[:-1] if sys.argv[1]=="partial" else tool)
assert os.write(1,batch)==len(batch)
for msg in sys.stdin:
    if "session/cancel" in msg:
        open(sys.argv[2],"w").close()
"#.into(),if partial {"partial"} else {"complete"}.into(),dir.join("bad-cancel").to_string_lossy().into_owned()];
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let (link, _) = connected(&record, 0).await;
    let budget = Duration::from_secs(4);
    let (mut h, text) =
        tokio::time::timeout(budget, link.entries.lock().await.recv()).await.unwrap().unwrap();
    assert_eq!(chunk_text(&text).as_deref(), Some("t".repeat(1024).as_str()));
    if ack {
        link.ack(h).await.unwrap();
    }
    let accepted =
        link.interrupt_text("s-buffered".into(), "step".into(), h, budget).await.unwrap();
    if !ack {
        link.ack(h).await.unwrap();
    }
    link.terminate(Duration::from_millis(500)).await.unwrap();
    let rest = read_until(&link, &mut h, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    let wrote = dir.join("bad-cancel").exists();
    assert!(
        !accepted
            && !wrote
            && !rest.iter().any(
                |(_, entry)| matches!(entry,Entry::Tap{msg,..} if msg["method"]=="session/cancel")
            ),
        "cancel crossed unread stdout, ack={ack} partial={partial}"
    );
}
#[tokio::test]
async fn a_text_interrupt_refuses_a_tool_held_behind_the_unacknowledged_text() {
    let _env = crate::env_guard::read().await;
    interrupt_with_unread_output(false, false).await;
}
#[tokio::test]
async fn a_text_interrupt_refuses_the_tool_as_the_text_is_acknowledged() {
    let _env = crate::env_guard::read().await;
    interrupt_with_unread_output(true, false).await;
}
#[tokio::test]
async fn a_text_interrupt_refuses_even_a_partial_line_after_acknowledgement() {
    let _env = crate::env_guard::read().await;
    interrupt_with_unread_output(true, true).await;
}

async fn dropped_tool_blocks_interrupt(case: &str) {
    let scratch = daemon_env::Scratch::new("yi");
    let dir = scratch.path().to_path_buf();
    let mut launch = spec(&dir, "s-dropped");
    if case == "replacement" {
        launch.holder = Some(agent_host::HolderSpec::default());
    }
    launch.program = "python3".into();
    launch.args=vec!["-c".into(),r#"
import sys,json
for s in sys.stdin:
    req=json.loads(s)
    if req.get("method")=="session/cancel":
        print(json.dumps({"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}),flush=True)
        continue
    if req.get("method")!="session/prompt":
        continue
    if req["id"]==1:
        if sys.argv[1]=="oversized":
            sys.stdout.buffer.write(b'{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-dropped","update":{"sessionUpdate":"tool_call","status":"in_progress","toolCallId":"work","title":"')
            for _ in range(64):
                sys.stdout.buffer.write(b'x'*(1<<20))
            sys.stdout.buffer.write(b'"}}}\n')
            sys.stdout.buffer.flush()
        elif sys.argv[1]=="invalid-id":
            print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-dropped","update":{"sessionUpdate":"tool_call","status":"in_progress","toolCallId":1729}}}),flush=True)
        else:
            print('{"jsonrpc":"2.0","method":"session/update","params":broken}',flush=True)
    print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-dropped","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ready"}}}}),flush=True)
"#.into(),case.into()];
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let (link, _) = connected(&record, 0).await;
    let mut h = 0;
    let budget = Duration::from_secs(4);
    let prompt = json!({"sessionId":"s-dropped","prompt":[{"type":"text","text":"hi"}]});
    request(&link, 1, "session/prompt", prompt.clone()).await;
    let entries = read_until(&link, &mut h, |e| chunk_text(e).as_deref() == Some("ready")).await;
    if case == "invalid-id" {
        assert!(entries.iter().any(|(_,e)| matches!(e,Entry::In{msg} if msg.pointer("/params/update/toolCallId")==Some(&json!(1729)))));
    } else {
        assert!(entries.iter().any(|(_, e)| matches!(e, Entry::Err { .. })));
    }
    let (link, lock) = if case == "replacement" {
        // The new host has the same stdout, without a copy of the prior
        // diagnostics or cancellations. Inherited work stays protected.
        let offset = link.take_offset_through(h).unwrap();
        let custody = {
            let rec = record.clone();
            tokio::task::spawn_blocking(move || agent_host::custody::take(&rec))
                .await
                .unwrap()
                .unwrap()
                .unwrap()
        };
        // SAFETY: this test owns the original host and its live lock.
        assert_eq!(unsafe { libc::kill(record.host_pid as i32, libc::SIGKILL) }, 0);
        wait_dead(lock).await;
        let replacement =
            agent_host::custody::respawn(&launcher(), &custody, h, 1, offset).await.unwrap();
        let (fresh, _) = connected(&replacement, h).await;
        (fresh, live_lock(&dir, &replacement))
    } else {
        (link, lock)
    };
    if matches!(case, "steered" | "carried") {
        let mut steer = prompt.clone();
        if case == "carried" {
            steer["prompt"] = json!([]);
            steer["_meta"] = json!({"carried":true});
        } else {
            steer["_meta"] = json!({"steer":true});
        }
        request(&link, 2, "session/prompt", steer).await;
        read_until(&link, &mut h, |e| chunk_text(e).as_deref() == Some("ready")).await;
    }
    let first = link.interrupt_text("s-dropped".into(), "first".into(), h, budget).await.unwrap();
    let mut next = false;
    if !first {
        request(&link, 3, "session/prompt", prompt).await;
        read_until(&link, &mut h, |e| chunk_text(e).as_deref() == Some("ready")).await;
        next = link.interrupt_text("s-dropped".into(), "new".into(), h, budget).await.unwrap();
    }
    // A daemon reconnect preserves its host. Replacing the Linux host
    // itself loses subreaper custody, even after a new prompt. Only a
    // deliberate Stop can then cancel it. Check actual delivery too.
    let lost_custody = cfg!(target_os = "linux") && case == "replacement";
    if lost_custody {
        assert!(!next, "a replacement cannot account for reparented work");
        link.line(
            json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s-dropped"}}),
        )
        .await
        .unwrap();
    } else {
        assert!(next, "genuinely new prompt remained blocked in {case}");
    }
    let delivery = read_until(&link, &mut h, |e| is_response(e, 3)).await;
    let cancellations = delivery.iter().filter(|(_, event)| {
        matches!(event, Entry::Tap { msg, .. }
            if msg["method"] == "session/cancel"
            && msg.pointer("/params/_meta/acpmux/yieldedTurn").is_none() == lost_custody)
    });
    assert_eq!(cancellations.count(), 1);
    link.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&link, &mut h, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    assert!(!first, "an interrupt crossed a discarded {case} line");
}

#[tokio::test]
async fn oversized_tool_output_blocks_an_interrupt() {
    let _env = crate::env_guard::read().await;
    dropped_tool_blocks_interrupt("oversized").await;
}

#[tokio::test]
async fn a_text_interrupt_refuses_an_unreadable_tool() {
    let _env = crate::env_guard::read().await;
    dropped_tool_blocks_interrupt("unreadable").await;
}

#[tokio::test]
async fn a_text_interrupt_after_a_steer_still_protects_a_dropped_tool() {
    let _env = crate::env_guard::read().await;
    dropped_tool_blocks_interrupt("steered").await;
}

#[tokio::test]
async fn a_text_interrupt_after_host_replacement_protects_the_inherited_turn() {
    let _env = crate::env_guard::read().await;
    dropped_tool_blocks_interrupt("replacement").await;
}

#[tokio::test]
async fn a_text_interrupt_after_a_carry_protects_a_dropped_tool() {
    let _env = crate::env_guard::read().await;
    dropped_tool_blocks_interrupt("carried").await;
}

#[tokio::test]
async fn a_text_interrupt_refuses_an_untrackable_tool_start() {
    let _env = crate::env_guard::read().await;
    dropped_tool_blocks_interrupt("invalid-id").await;
}

/// The harness keeps running if its host stalls. No further output,
/// registered work or journal entry reveals the command it starts.
async fn silent_harness_at_delivery(stall: bool, shell: bool) {
    let scratch = daemon_env::Scratch::new("yi");
    let dir = scratch.path().to_path_buf();
    let mut launch = spec(&dir, "s-late");
    launch.program = "python3".into();
    launch.args=vec!["-c".into(),r#"
import sys, json, subprocess, pathlib, time
root=pathlib.Path(sys.argv[1])
for line in sys.stdin:
    event=json.loads(line)
    if event.get("method") == "session/prompt":
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-late","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"live"}}}}),flush=True)
        while not (root/"go").exists():
            time.sleep(.005)
        if sys.argv[2]=="true":
            cmd='fifo=$1 out=$2 limit=$3; echo $$ > "$1"; sleep 120; :'
            proc=subprocess.Popen(["/bin/bash","-c",cmd,"bash",str(root/"child")],stdin=subprocess.DEVNULL)
"#.into(),dir.to_string_lossy().into_owned(),shell.to_string()];
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let (link, _) = connected(&record, 0).await;
    let mut h = 0;
    request(
        &link,
        1,
        "session/prompt",
        json!({"sessionId":"s-late","prompt":[{"type":"text","text":"hello"}]}),
    )
    .await;
    read_until(&link, &mut h, |e| chunk_text(e).as_deref() == Some("live")).await;
    let budget = Duration::from_secs(5);
    let expired = if stall {
        // SAFETY: the test owns this host, holds the live lock and resumes
        // it before any assertion or teardown.
        assert_eq!(unsafe { libc::kill(record.host_pid as i32, libc::SIGSTOP) }, 0);
        link.interrupt_text("s-late".into(), "late".into(), h, Duration::from_millis(120))
            .await
            .is_err()
    } else {
        true
    };
    let released = std::fs::write(dir.join("go"), b"go").is_ok();
    let ready = tokio::time::timeout(budget, async {
        while shell && !dir.join("child").exists() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await;
    if stall {
        // SAFETY: only the child host paused just above.
        assert_eq!(unsafe { libc::kill(record.host_pid as i32, libc::SIGCONT) }, 0);
    }
    assert!(released && ready.is_ok() && expired);
    if !stall {
        let _ = link.interrupt_text("s-late".into(), "late".into(), h, budget).await.unwrap();
    }
    // Ordered after the query, even when its own waiter timed out.
    let before = h;
    let after = link.replay_end_within(budget).await.unwrap();
    link.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&link, &mut h, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    assert_eq!(after, before, "cancel was delivered, stall={stall} shell={shell}");
}

#[tokio::test]
async fn a_text_interrupt_cannot_outlive_its_waiter() {
    let _env = crate::env_guard::read().await;
    silent_harness_at_delivery(true, false).await;
}
#[tokio::test]
async fn a_text_interrupt_protects_live_bash_wrappers() {
    let _env = crate::env_guard::read().await;
    silent_harness_at_delivery(false, true).await;
}
#[tokio::test]
async fn a_text_interrupt_cannot_arrive_after_a_silent_command_starts() {
    let _env = crate::env_guard::read().await;
    silent_harness_at_delivery(true, true).await;
}

#[test]
fn a_text_interrupt_cannot_be_read_as_an_unchecked_legacy_query() {
    let _env = crate::env_guard::read_blocking();
    let check = agent_host::TextInterrupt {
        session_id: "s".into(),
        turn_id: "t".into(),
        through: 4,
        deadline_ns: 321,
    };
    let current = ControllerFrame::Query { id: 1, interrupt_text: Some(check.clone()) };
    let wire = serde_json::to_value(&current).unwrap();
    assert!(
        wire.get("interrupt_text").is_none() && wire.get("checked_text_interrupt").is_none(),
        "an older host could write without checking expiry or relays"
    );
    assert_eq!(serde_json::from_value::<ControllerFrame>(wire).unwrap(), current);
    let old = json!({"t":"query","id":1,"interrupt_text":check});
    assert!(matches!(
        serde_json::from_value::<ControllerFrame>(old).unwrap(),
        ControllerFrame::Query { interrupt_text: None, .. }
    ));
}

#[tokio::test]
async fn a_text_interrupt_waits_for_approval_delivery_at_the_host() {
    let _env = crate::env_guard::read().await;
    let scratch = daemon_env::Scratch::new("yi");
    let dir = scratch.path().to_path_buf();
    let mut launch = spec(&dir, "s-ask");
    launch.program = "python3".into();
    launch.args=vec!["-c".into(),r#"
import json,sys
for line in sys.stdin:
    req=json.loads(line)
    if req.get("method")=="session/prompt":
        print(json.dumps({"jsonrpc":"2.0","id":97,"method":"session/request_permission","params":{"sessionId":"s-ask","options":[]}}),flush=True)
        text="question"
    elif req.get("id")==97:
        text="answered"
    else:
        continue
    print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-ask","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":text}}}}),flush=True)
"#.into()];
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let (link, _) = connected(&record, 0).await;
    let mut h = 0;
    request(
        &link,
        1,
        "session/prompt",
        json!({"sessionId":"s-ask","prompt":[{"type":"text","text":"hello"}]}),
    )
    .await;
    read_until(&link, &mut h, |e| chunk_text(e).as_deref() == Some("question")).await;
    link.detach().await.unwrap();
    drop(link);
    let (link, _) = connected(&record, h).await;
    let budget = Duration::from_secs(4);
    let early = link.interrupt_text("s-ask".into(), "step".into(), h, budget).await.unwrap();
    link.line(json!({"jsonrpc":"2.0","id":97,"result":{"outcome":{"outcome":"cancelled"}}}))
        .await
        .unwrap();
    read_until(&link, &mut h, |e| chunk_text(e).as_deref() == Some("answered")).await;
    let delivered = link.interrupt_text("s-ask".into(), "step".into(), h, budget).await.unwrap();
    link.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&link, &mut h, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    assert!(!early, "cancel got ahead of an undelivered approval");
    assert!(delivered, "the answer was delivered but the step remained protected");
}

/// The session advertises one stdio server. An idle server is not
/// in-flight work. A job the server started is, even with no ACP tool.
async fn server_at_yield(idle: bool, job: bool) {
    let scratch = daemon_env::Scratch::new("yi");
    let dir = scratch.path().to_path_buf();
    let mut launch = spec(&dir, "s-y");
    if idle {
        launch.orphan_exit = Some(agent_host::OrphanExit {
            idle_ms: 60000,
            servers: Vec::new(),
            path: launch.env.iter().find(|(k, _)| k == "PATH").unwrap().1.clone(),
            cwd: dir.clone(),
        });
    }
    launch.args = vec!["-c".into(), r#"
import json, subprocess, sys
for line in sys.stdin:
    m=json.loads(line)
    if m.get("method")=="session/new":
        server=m["params"]["mcpServers"][0]
        child=subprocess.Popen([server["command"],*server["args"]],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE)
        assert child.stdout.readline()==b"ready\n"
        print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":{"sessionId":"s-y"}}),flush=True)
    if m.get("method")=="session/prompt":
        update={"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"live"}}
        print(json.dumps({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-y","update":update}}),flush=True)
"#.into()];
    std::fs::write(
        dir.join("server.py"),
        r#"
import subprocess,sys,time
if sys.argv[1]=="true":
    child=subprocess.Popen(["/bin/sh","-c","sleep 120; :"])
print("ready",flush=True)
time.sleep(120)
"#,
    )
    .unwrap();
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let (link, _) = connected(&record, 0).await;
    let mut logged = 0;
    let server = json!({"name":"example","command":"python3","args":["./server.py",job.to_string()],"env":[]});
    request(&link, 1, "session/new", json!({"cwd":dir,"mcpServers":[server]})).await;
    read_until(&link, &mut logged, |e| is_response(e, 1)).await;
    request(
        &link,
        2,
        "session/prompt",
        json!({"sessionId":"s-y","prompt":[{"type":"text","text":"hello"}]}),
    )
    .await;
    read_until(&link, &mut logged, |e| chunk_text(e).as_deref() == Some("live")).await;
    let accepted = link
        .interrupt_text("s-y".into(), "yield".into(), logged, Duration::from_secs(5))
        .await
        .unwrap();
    link.terminate(Duration::from_millis(500)).await.unwrap();
    read_until(&link, &mut logged, |e| matches!(e, Entry::Exit { .. })).await;
    wait_dead(lock).await;
    assert_eq!(accepted, !job, "idle hibernation={idle}, child job={job}");
}

#[tokio::test]
async fn a_text_interrupt_checks_active_mcp_work_without_hibernation() {
    let _env = crate::env_guard::read().await;
    server_at_yield(false, true).await;
    server_at_yield(false, false).await;
}

#[tokio::test]
async fn a_text_interrupt_checks_active_mcp_work_with_hibernation() {
    let _env = crate::env_guard::read().await;
    server_at_yield(true, true).await;
    server_at_yield(true, false).await;
}

/// A detached dev server can belong to a later terminal. Watching for
/// orphans may block conditional interruption but must not expand the
/// cleanup tree. Finish a prompt and end the host as idle shutdown does.
#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_text_interrupt_watch_never_claims_a_detached_server_for_cleanup() {
    let _env = crate::env_guard::read().await;
    detached_after("normal").await;
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_sweep_never_claims_a_detached_server_for_cleanup() {
    let _env = crate::env_guard::read().await;
    detached_after("sweep").await;
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_wedged_host_never_claims_a_detached_server_for_cleanup() {
    let _env = crate::env_guard::read().await;
    detached_after("wedged").await;
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn an_unreadable_wedged_host_never_claims_a_detached_server_for_cleanup() {
    let _env = crate::env_guard::read().await;
    detached_after("unreadable").await;
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_sweep_without_the_leader_field_never_claims_a_detached_server() {
    let _env = crate::env_guard::read().await;
    detached_after("missing-leader").await;
}

#[cfg(target_os = "linux")]
#[tokio::test]
async fn a_wedged_host_without_its_record_never_claims_a_detached_server() {
    let _env = crate::env_guard::read().await;
    detached_after("no-record").await;
}

#[cfg(target_os = "linux")]
async fn detached_after(path: &str) {
    let scratch = daemon_env::Scratch::new("detach");
    let dir = scratch.path().to_path_buf();
    let mut launch = spec(&dir, "s-detach");
    launch.program = "python3".into();
    let server = r#"
import pathlib,sys,time
root=pathlib.Path(sys.argv[1])
(root/"ready").touch()
limit=time.monotonic()+30
while time.monotonic()<limit and root.is_dir():
    if (root/"after").exists():
        (root/"alive").touch()
        break
    time.sleep(.01)
"#;
    std::fs::write(dir.join("server.py"), server).unwrap();
    launch.args=vec!["-c".into(),r#"
import json,subprocess,sys,pathlib,time
root=pathlib.Path(sys.argv[1])
for line in sys.stdin:
    m=json.loads(line)
    if m.get("method")!="session/prompt":
        continue
    helper="import subprocess,sys;subprocess.Popen([sys.executable,sys.argv[1],sys.argv[2]],start_new_session=True,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)"
    subprocess.run([sys.executable,"-c",helper,str(root/"server.py"),str(root)],check=True)
    while not (root/"ready").exists():
        time.sleep(.01)
    print(json.dumps({"jsonrpc":"2.0","id":m["id"],"result":{"stopReason":"end_turn"}}),flush=True)
"#.into(),dir.to_string_lossy().into_owned()];
    let record = link::spawn(&launcher(), &launch).await.unwrap();
    let lock = live_lock(&dir, &record);
    let (link, _) = connected(&record, 0).await;
    let mut h = 0;
    request(
        &link,
        1,
        "session/prompt",
        json!({"sessionId":"s-detach","prompt":[{"type":"text","text":"start"}]}),
    )
    .await;
    read_until(&link, &mut h, |e| is_response(e, 1)).await;
    assert!(dir.join("ready").is_file());
    let hosts = dir.join("hosts");
    match path {
        "sweep" | "missing-leader" => {
            if path == "missing-leader" {
                let file = agent_host::record_path(&hosts, "s-detach");
                let mut value: serde_json::Value =
                    serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
                assert!(value.as_object_mut().unwrap().remove("harness_pid").is_some());
                std::fs::write(&file, serde_json::to_vec(&value).unwrap()).unwrap();
            }
            let owned = agent_host::sweep::running_hosts(&hosts);
            assert_eq!(owned.len(), 1);
            assert_eq!(owned[0].host_pid, record.host_pid);
            let live = agent_host::sweep::end_hosts(
                &*acpmux::clock::TokioClock::new(),
                owned,
                Duration::from_secs(2),
            )
            .await;
            assert!(live.is_empty());
        }
        "wedged" | "unreadable" | "no-record" => {
            // SAFETY: this test holds the launch record and live lock of its own host.
            assert_eq!(unsafe { libc::kill(record.host_pid as i32, libc::SIGSTOP) }, 0);
            // A file watcher can also initiate an ordinary shutdown.
            // Prove the host is stopped before damaging its record.
            tokio::time::timeout(Duration::from_secs(4), async {
                let path = format!("/proc/{}/status", record.host_pid);
                loop {
                    let state = std::fs::read_to_string(&path).unwrap();
                    if state.lines().any(|s| {
                        s.starts_with("State:") && s.split_whitespace().nth(1) == Some("T")
                    }) {
                        break;
                    }
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            })
            .await
            .unwrap();
            if path == "no-record" {
                std::fs::remove_file(agent_host::record_path(&hosts, "s-detach")).unwrap();
            }
            if path == "unreadable" {
                let file = agent_host::record_path(&hosts, "s-detach");
                let mut value: serde_json::Value =
                    serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
                assert!(value.as_object_mut().unwrap().remove("owner_token").is_some());
                std::fs::write(&file, serde_json::to_vec(&value).unwrap()).unwrap();
                let (known, bad) = agent_host::load_records(&hosts).unwrap();
                assert!(known.is_empty());
                assert_eq!(bad.len(), 1);
                assert_eq!(bad[0].harness_pid, record.harness_pid);
                assert!(bad[0].harness_pid.is_some());
            }
            let ended = tokio::task::spawn_blocking(move || {
                agent_host::terminate_unadoptable(
                    &hosts,
                    "s-detach",
                    Some(&record.start_nonce),
                    Some(record.host_pid),
                )
            })
            .await
            .unwrap()
            .unwrap();
            assert!(ended, "forced termination failed");
        }
        "normal" => {
            link.terminate(Duration::from_millis(500)).await.unwrap();
            read_until(&link, &mut h, |e| matches!(e, Entry::Exit { .. })).await;
        }
        _ => panic!("unknown shutdown route"),
    }
    wait_dead(lock).await;
    std::fs::write(dir.join("after"), b"ping").unwrap();
    let limit = std::time::Instant::now() + Duration::from_secs(3);
    while !dir.join("alive").is_file() {
        assert!(std::time::Instant::now() < limit, "ending the host killed the independent server");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}
