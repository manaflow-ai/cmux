//! `session stop --if-idle` (`hub/stop_if_idle.rs`) never ends an agent host this daemon could
//! not adopt: what runs there is unknown to it, and the idle pass leaves such a host alone too.
//! A plain stop still ends it, as before.

use super::*;

#[tokio::test]
async fn a_conditional_stop_refuses_an_unadopted_host_and_a_plain_stop_still_ends_it() {
    let mut daemon = Daemon::new("ifidleunad", "approve-all");
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    // A record this build cannot read: the next daemon cannot adopt the host.
    let record = daemon.home.join("hosts").join(format!("{session}.json"));
    let mut unreadable: Value = serde_json::from_slice(&std::fs::read(&record).unwrap()).unwrap();
    unreadable["record_version"] = json!(99);
    std::fs::write(&record, unreadable.to_string()).unwrap();
    daemon.start();
    daemon.wait_event(&session, "host_unadoptable", |e| e["kind"] == "host_unadoptable");
    let mut rpc = daemon.rpc().await;
    let stop = json!({"sessionId": session, "ifIdle": true});
    let refused = rpc.reply("_acpmux/kill", stop).await;
    assert_eq!(refused["error"]["data"]["reason"], "busy", "{refused}");
    assert_eq!(refused["error"]["data"]["busyWith"], "unadopted_host", "{refused}");
    assert!(alive(harness_pid), "a refused conditional stop ended the unadopted host");
    rpc.call("_acpmux/kill", json!({"sessionId": session})).await;
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "a plain stop left the unadopted host running"
    );
}

/// Review 3 of #28439: host records that cannot be read (`ACPMUX_TEST_HOST_RECORDS_FAIL_FILE`)
/// prove no host gone, so a conditional stop is refused until they can be read; the host it may
/// hide runs on.
#[tokio::test]
async fn a_conditional_stop_refuses_while_the_host_records_cannot_be_read() {
    let flag = std::env::temp_dir().join(format!("amd-ifidle-records-flag-{}", std::process::id()));
    let flag_env = flag.to_string_lossy().into_owned();
    let env = [("ACPMUX_TEST_HOST_RECORDS_FAIL_FILE", flag_env.as_str())];
    let mut daemon = Daemon::with_env("ifidlerec", "approve-all", &env);
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    std::fs::write(&flag, "").unwrap();
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let refused = rpc.reply("_acpmux/kill", json!({"sessionId": session, "ifIdle": true})).await;
    let hidden_ran_on = alive(harness_pid);
    let _ = std::fs::remove_file(&flag);
    assert_eq!(refused["error"]["data"]["busyWith"], "unadopted_host", "{refused}");
    assert!(hidden_ran_on, "a refused conditional stop ended the host the records hid");
    rpc.call("_acpmux/kill", json!({"sessionId": session})).await;
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "a plain stop left the host running once the records could be read"
    );
}

/// Exercise both halves of a real daemon handoff. A client reading an
/// old page must reread before taking over. The same guarded request
/// must not stop a command even after its newest page is available.
#[tokio::test]
async fn a_text_interrupt_on_a_replacement_daemon_yields_only_text() {
    for (tag, text, guarded) in [("itext", "ticking:240:250", false), ("ijob", "tool-hang", true)] {
        let mut daemon = Daemon::new(tag, "approve-all");
        let session = new_session(&daemon).await;
        let mut first = daemon.rpc().await;
        first
            .send(
                "session/prompt",
                json!({"sessionId":session,"prompt":[{"type":"text","text":text}]}),
            )
            .await;
        daemon.wait_event(&session, "started", |e| {
            if guarded { e["kind"] == "tool_call" } else { e.to_string().contains("tick1 ") }
        });
        let pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
        daemon.sigterm();
        drop(first);
        assert!(alive(pid));
        daemon.start();
        let mut client = daemon.rpc().await;
        let hello = client
            .call(
                "initialize",
                json!({"protocolVersion":1,"clientInfo":{"name":"chief-check","version":"0"}}),
            )
            .await;
        assert!(
            hello["_meta"]["acpmux"]["features"]
                .as_array()
                .unwrap()
                .iter()
                .any(|f| f == "cancelTextAtRevision")
        );
        let interrupt = |revision: Value| json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":revision}}});
        daemon.wait_event(&session, "host_adopted", |e| e["kind"] == "host_adopted");
        until_turn_restored(&daemon, &session).await;
        if guarded {
            let rows = client.call("_acpmux/sessions", json!({})).await;
            let row = rows["sessions"]
                .as_array()
                .unwrap()
                .iter()
                .find(|row| row["sessionId"] == session)
                .unwrap();
            assert_eq!(row["turn"]["activity"], "Run a long build", "{row}");
        }
        let bad = client.reply("session/cancel", interrupt(json!("invalid"))).await;
        assert_eq!(bad["error"]["code"], -32602, "{bad}");
        // A bare alias may already have been re-used at the same
        // revision. It must never be resolved before the exact-id check.
        let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
        let name = info["name"].as_str().unwrap();
        assert_ne!(name, session);
        let prefix = session.get(..session.len().saturating_sub(1)).unwrap();
        for other in [name, prefix] {
            let mut aliased = interrupt(json!(0));
            aliased["sessionId"] = json!(other);
            let refusal = client.reply("session/cancel", aliased.clone()).await;
            assert_eq!(refusal["error"]["code"], -32602, "{other}: {refusal}");
            aliased["_meta"]["acpmux"]["via"] = json!("device");
            let refusal = client.reply("session/cancel", aliased).await;
            assert_eq!(refusal["error"]["code"], -32602, "{other} via device: {refusal}");
        }
        let wrong = client.reply("_acpmux/kill", interrupt(json!(0))).await;
        assert_eq!(wrong["error"]["code"], -32602, "{wrong}");
        let stale = client.reply("session/cancel", interrupt(json!(0))).await;
        assert_eq!(stale["error"]["code"], -32030, "{stale}");
        let start = std::time::Instant::now();
        loop {
            let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
            let rev = info["lastSeq"].as_u64().unwrap_or_else(|| panic!("{info}"));
            let reply = client.reply("session/cancel", interrupt(json!(rev))).await;
            if guarded {
                assert_eq!(reply["error"]["code"], -32030, "{reply}");
                assert!(alive(pid));
                let denied = client
                    .reply(
                        "_acpmux/kill",
                        json!({"sessionId":session,"ifIdle":true,"expectRevision":rev}),
                    )
                    .await;
                assert_eq!(denied["error"]["data"]["reason"], "busy", "{denied}");
                assert!(!daemon.events(&session).iter().any(|e| e["kind"] == "turn_result"));
                break;
            }
            if reply["result"]["accepted"] == true {
                break;
            }
            assert_eq!(reply["error"]["code"], -32030, "{reply}");
            assert!(start.elapsed() < Duration::from_secs(6), "no text takeover {info} {reply}");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        if !guarded {
            let result = daemon.wait_event(&session, "turn result", |e| e["kind"] == "turn_result");
            assert!(result.to_string().contains("cancelled"), "{result}");
            assert_eq!(result["msg"]["stopCause"], "requested", "{result}");
            assert_eq!(result["msg"]["textYield"], true, "{result}");
            assert!(alive(pid));
            let next = client
                .call(
                    "session/prompt",
                    json!({"sessionId":session,"prompt":[{"type":"text","text":"hello"}]}),
                )
                .await;
            assert_eq!(next["stopReason"], "end_turn");
        }
        client.call("_acpmux/kill", json!({"sessionId":session})).await;
    }
}

#[tokio::test]
async fn a_foreground_child_still_executing_after_adoption_prevents_text_takeover() {
    let (daemon, session, gate, entry) = adopted_after("it-child", "child-gate", |e| {
        e["kind"] == "tool_call" && e["msg"].pointer("/params/_meta/acpmux/subagent").is_some()
    })
    .await;
    assert_eq!(entry["subagentsRunning"], 1, "{entry}");
    assert!(entry["turn"]["activity"].is_null(), "{entry}");
    let mut client = daemon.rpc().await;
    let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
    let revision = info["lastSeq"].as_u64().unwrap();
    let reply = client
        .reply(
            "session/cancel",
            json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":revision}}}),
        )
        .await;
    assert_eq!(reply["error"]["code"], -32030, "{reply}");
    assert!(
        !daemon
            .events(&session)
            .iter()
            .any(|e| e["kind"] == "stopping" || e["kind"] == "turn_result")
    );
    ends_its_turn(&daemon, &session, &gate);
}

#[tokio::test]
async fn a_command_with_a_published_exit_can_yield_during_the_following_text() {
    let (daemon, session, gate, _) =
        adopted_after("it-tool", "tool-then-cancel", |e| e["kind"] == "tool_call").await;
    let mut client = daemon.rpc().await;
    let interrupt = |revision| json!({"sessionId": session, "_meta": {"acpmux": {"ifTextAtRevision": revision}}});
    let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
    let busy = info["lastSeq"].as_u64().unwrap();
    let denial = client.reply("session/cancel", interrupt(busy)).await;
    assert_eq!(denial["error"]["code"], -32030, "{denial}");
    std::fs::write(gate, b"finish").unwrap();
    daemon.wait_event(&session, "published command result", |e| {
        e["kind"] == "tool_call_update" && e["msg"]["params"]["update"]["status"] == "completed"
    });
    daemon.wait_event(&session, "following text", |e| chunk(e, "running"));
    let stale = client.reply("session/cancel", interrupt(busy)).await;
    assert_eq!(stale["error"]["code"], -32030, "{stale}");
    let start = std::time::Instant::now();
    loop {
        let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
        let rev = info["lastSeq"].as_u64().unwrap();
        assert!(rev > busy);
        let reply = client.reply("session/cancel", interrupt(rev)).await;
        if reply["result"]["accepted"] == true {
            break;
        }
        assert_eq!(reply["error"]["code"], -32030, "{reply}");
        assert!(start.elapsed() < Duration::from_secs(6), "no yield {info} {reply}");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let result = daemon.wait_event(&session, "turn result", |e| e["kind"] == "turn_result");
    assert!(result.to_string().contains("cancelled"), "{result}");
    assert_eq!(result["msg"]["stopCause"], "requested", "{result}");
    client.call("_acpmux/kill", json!({"sessionId":session})).await;
}

#[tokio::test]
async fn a_text_interrupt_does_not_inherit_an_unpaired_tool_from_a_prior_turn() {
    let daemon = Daemon::new("it-quiet", "approve-all");
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    let prompt = |text: &str| json!({"sessionId": session, "prompt":[{"type":"text","text":text}]});
    let result = client.call("session/prompt", prompt("quiet-tool")).await;
    assert_eq!(result["stopReason"], "end_turn");
    let history = daemon.events(&session);
    assert!(history.iter().any(|e| e["kind"] == "tool_call"));
    assert!(!history.iter().any(|e| e["kind"] == "tool_call_update"));
    let mut speaker = daemon.rpc().await;
    speaker.send("session/prompt", prompt("until-cancel")).await;
    daemon.wait_event(&session, "a new text-only turn", |e| chunk(e, "running"));
    let start = std::time::Instant::now();
    loop {
        let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
        let reply = client.reply("session/cancel",json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}})).await;
        if reply["result"]["accepted"] == true {
            break;
        }
        assert_eq!(reply["error"]["code"], -32030, "{reply}");
        assert!(
            start.elapsed() < Duration::from_secs(4),
            "older tool blocked the next turn: {reply}"
        );
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    let result = daemon.wait_event(&session, "yielded text", |e| {
        e["kind"] == "turn_result" && e.to_string().contains("cancelled")
    });
    assert_eq!(result["msg"]["stopCause"], "requested", "{result}");
    let next = client.call("session/prompt", prompt("hello")).await;
    assert_eq!(next["stopReason"], "end_turn");
    daemon.wait_event(&session, "a cause for the model", |e| {
        e["msg"]["params"]["update"]["content"]["text"]
            .as_str()
            .is_some_and(|s| s.contains("a client asking to pause the current reply"))
    });
    client.call("_acpmux/kill", json!({"sessionId":session})).await;
}

#[tokio::test]
async fn a_text_interrupt_names_its_requester_after_a_second_controller_takes_over() {
    held_interrupt_across_handoff(false).await;
}

#[tokio::test]
async fn a_text_interrupt_cannot_relabel_a_stop_across_handoff() {
    held_interrupt_across_handoff(true).await;
}

async fn held_interrupt_across_handoff(stop: bool) {
    let name = if stop { "it-restop" } else { "it-reyield" };
    let mut daemon = Daemon::new(name, "approve-all");
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("release-yield");
    make_fifo(&gate);
    let mut client = daemon.rpc().await;
    let prompt = |text: &str| json!({"sessionId": session, "prompt":[{"type":"text","text":text}]});
    let mut speaker = daemon.rpc().await;
    speaker.send("session/prompt", prompt(&format!("hold-yield: {}", gate.display()))).await;
    daemon.wait_event(&session, "a new text-only turn", |e| chunk(e, "running"));
    if stop {
        client.call("session/cancel", json!({"sessionId": session})).await;
    } else {
        let start = std::time::Instant::now();
        loop {
            let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
            let reply = client.reply("session/cancel",json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}})).await;
            if reply["result"]["accepted"] == true {
                break;
            }
            assert_eq!(reply["error"]["code"], -32030, "{reply}");
            assert!(start.elapsed() < Duration::from_secs(4), "host would not yield: {reply}");
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    }
    daemon
        .wait_event(&session, "the harness received the interrupt", |e| chunk(e, "received-yield"));
    daemon.sigterm();
    drop(client);
    drop(speaker);
    daemon.start();
    let mut client = daemon.rpc().await;
    daemon.wait_event(&session, "host adopted", |e| e["kind"] == "host_adopted");
    until_turn_restored(&daemon, &session).await;
    // Even a fresh revision may not arm the next prompt while the
    // current prompt's cancellation is awaiting its result.
    let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
    let duplicate = client
        .reply(
            "session/cancel",
            json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}}),
        )
        .await;
    std::fs::write(gate, b"finish").unwrap();
    assert_eq!(
        duplicate["error"]["code"], -32030,
        "a fresh cursor armed a second cancel: {duplicate}"
    );
    let result = daemon.wait_event(&session, "yielded text", |e| {
        e["kind"] == "turn_result" && e.to_string().contains("cancelled")
    });
    assert_eq!(result["msg"]["textYield"] == true, !stop, "{result}");
    assert_eq!(result["msg"]["stopCause"], "requested", "{result}");
    let next = client.call("session/prompt", prompt("hello")).await;
    assert_eq!(next["stopReason"], "end_turn");
    let note = |e: &Value| {
        e["msg"]["params"]["update"]["content"]["text"]
            .as_str()
            .is_some_and(|s| s.contains("a client asking to pause the current reply"))
    };
    if stop {
        assert!(!daemon.events(&session).iter().any(note));
    } else {
        daemon.wait_event(&session, "a cause for the model", note);
    }
    client.call("_acpmux/kill", json!({"sessionId":session})).await;
}

/// The previous daemon deliberately omitted a plan from the journal.
/// Its adoption is uncertain. A subsequent prompt has a fresh boundary.
#[tokio::test]
async fn a_text_interrupt_after_a_filtered_plan_requires_a_fresh_turn() {
    let mut daemon = Daemon::new("it-plan-gap", "approve-all");
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("plan-yield");
    let plan = gate.with_extension("plan");
    make_fifo(&plan);
    let resume = gate.with_extension("resume");
    make_fifo(&resume);
    make_fifo(&gate);
    let prompt = |text: &str| json!({"sessionId":session, "prompt":[{"type":"text","text":text}]});
    let mut first = daemon.rpc().await;
    first.send("session/prompt", prompt(&format!("plan-gate: {}", gate.display()))).await;
    daemon.wait_event(&session, "before the omitted plan", |e| chunk(e, "before-gate"));
    daemon.sigterm();
    drop(first);
    // Reproduce an omitted, acknowledged entry explicitly. The old
    // daemon is gone before we take the link. Never race its reader.
    let record = serde_json::from_value(daemon.host_record(&session)).unwrap();
    use acpmux::agent_host::{Entry, link};
    let through =
        daemon.events(&session).iter().filter_map(|e| e["hostSeq"].as_u64()).max().unwrap();
    let link::Connect::Ready(controller, adopted) = link::connect(record, through).await.unwrap()
    else {
        panic!("the fixture needs a compatible host");
    };
    assert!(adopted.acked_h <= through, "the fixture should start at a complete prefix");
    std::fs::write(&plan, b"issue plan").unwrap();
    tokio::time::timeout(Duration::from_secs(10), async {
        let mut entries = controller.entries.lock().await;
        loop {
            let (h, entry) = entries.recv().await.expect("host connected");
            if matches!(entry, Entry::In { msg } if msg.pointer("/params/update/sessionUpdate").and_then(Value::as_str)==Some("plan")) {
                controller.ack(h).await.unwrap();
                break;
            }
        }
    }).await.expect("plan received and acknowledged");
    controller.detach().await.unwrap();
    drop(controller);
    daemon.start();
    let mut client = daemon.rpc().await;
    daemon.wait_event(&session, "host adopted", |e| e["kind"] == "host_adopted");
    until_turn_restored(&daemon, &session).await;
    let interrupt = |info: &Value| json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}});
    let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
    let refusal = client.reply("session/cancel", interrupt(&info)).await;
    assert_eq!(refusal["error"]["code"], -32030, "pre-gap text is unsafe: {refusal}");
    // Once a newer chunk is logged the previous hole lies inside the
    // journal. A second adoption must still respect that hole.
    std::fs::write(&resume, b"chunk").unwrap();
    daemon.wait_event(&session, "newer text", |e| chunk(e, "after-plan"));
    daemon.sigterm();
    drop(client);
    daemon.start();
    let mut client = daemon.rpc().await;
    until_turn_restored(&daemon, &session).await;
    let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
    let refusal = client.reply("session/cancel", interrupt(&info)).await;
    assert_eq!(refusal["error"]["code"], -32030, "lost gap on second adoption: {refusal}");
    std::fs::write(gate, b"finish").unwrap();
    daemon.wait_event(&session, "previous prompt ends", |e| e["kind"] == "turn_result");
    let mut second = daemon.rpc().await;
    second.send("session/prompt", prompt("until-cancel")).await;
    daemon.wait_event(&session, "fresh text", |e| chunk(e, "running"));
    let start = std::time::Instant::now();
    loop {
        let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
        let reply = client.reply("session/cancel", interrupt(&info)).await;
        if reply["result"]["accepted"] == true {
            break;
        }
        assert_eq!(reply["error"]["code"], -32030, "{reply}");
        assert!(start.elapsed() < Duration::from_secs(4), "old gap blocked fresh text: {reply}");
        tokio::time::sleep(Duration::from_millis(35)).await;
    }
    daemon.wait_event(&session, "yielded fresh text", |e| {
        e["kind"] == "turn_result" && e.to_string().contains("cancelled")
    });
    client.call("_acpmux/kill", json!({"sessionId":session})).await;
}

/// An ACP agent can start a shell before publishing a tool call.
#[tokio::test]
async fn a_text_interrupt_protects_an_unreported_subprocess() {
    protect_unreported("it-child-yield", "class-wait").await;
}

#[tokio::test]
async fn a_text_interrupt_protects_a_reparented_group_member() {
    protect_unreported("it-orphan-yield", "orphan-wait").await;
}

async fn protect_unreported(tag: &str, kind: &str) {
    let daemon = Daemon::new(tag, "approve-all");
    let session = new_session(&daemon).await;
    let out = daemon.home.join("probe");
    let gate = out.with_extension("gate");
    make_fifo(&gate);
    let mut first = daemon.rpc().await;
    let text = format!("{kind}: {}", out.display());
    first
        .send("session/prompt", json!({"sessionId":session,"prompt":[{"type":"text","text":text}]}))
        .await;
    let start = std::time::Instant::now();
    while !out.exists() {
        assert!(start.elapsed() < Duration::from_secs(10), "missing child");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let child: Value = serde_json::from_slice(&std::fs::read(&out).unwrap()).unwrap();
    std::fs::write(&gate, b"chunk").unwrap();
    daemon.wait_event(&session, "text with a child", |e| chunk(e, "done"));
    let mut client = daemon.rpc().await;
    let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
    assert!(alive(child["sleeper"].as_i64().unwrap()));
    let reply = client
        .reply(
            "session/cancel",
            json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}}),
        )
        .await;
    assert_eq!(reply["error"]["code"], -32030, "crossed an unreported subprocess: {reply}");
    if kind == "orphan-wait" {
        let pid = i32::try_from(child["sleeper"].as_i64().unwrap()).unwrap();
        assert!(pid > 1);
        // SAFETY: the test harness just reported its own long-lived
        // sleeper. Stop only it and verify the host releases the fence.
        assert_eq!(unsafe { libc::kill(pid, libc::SIGTERM) }, 0);
        let start = std::time::Instant::now();
        loop {
            let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
            let answer=client.reply("session/cancel",json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}})).await;
            if answer["result"]["accepted"] == true {
                break;
            }
            assert_eq!(answer["error"]["code"], -32030, "{answer}");
            assert!(
                start.elapsed() < Duration::from_secs(6),
                "exited orphan still blocked the interrupt: {answer}"
            );
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    }
    std::fs::write(&gate, b"finish").unwrap();
    daemon.wait_event(&session, "agent finished", |e| e["kind"] == "turn_result");
    client.call("_acpmux/kill", json!({"sessionId":session})).await;
}

#[tokio::test]
async fn a_text_interrupt_respects_a_filtered_call_before_durable_text() {
    let (daemon, session, gate, _) =
        adopted_after("hidden-call", "hidden-call", |e| chunk(e, "after-hidden")).await;
    assert!(!daemon.events(&session).iter().any(|event| event["kind"] == "tool_call"));
    let mut rpc = daemon.rpc().await;
    let info = rpc.call("_acpmux/info", json!({"sessionId":session})).await;
    let reply = rpc
        .reply(
            "session/cancel",
            json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}}),
        )
        .await;
    ends_its_turn(&daemon, &session, &gate);
    assert_eq!(reply["error"]["code"], -32030, "crossed a filtered call: {reply}");
}

#[tokio::test]
async fn a_text_interrupt_protects_an_open_mcp_card_even_at_its_latest_revision() {
    let (daemon, session, gate, _) =
        adopted_after("it-card", "tool-then-cancel", |e| e["kind"] == "tool_call").await;
    std::fs::write(gate, b"finish").unwrap();
    daemon.wait_event(&session, "following text", |e| chunk(e, "running"));
    let mut asker = daemon.rpc().await;
    asker.send("_acpmux/mcp_connect_request", json!({"sessionId":session,"server":"linear"})).await;
    daemon.wait_event(&session, "open approval", |e| e["kind"] == "mcp_connect_request");
    let mut client = daemon.rpc().await;
    let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
    let reply = client
        .reply(
            "session/cancel",
            json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}}),
        )
        .await;
    client.call("_acpmux/kill", json!({"sessionId":session})).await;
    assert_eq!(reply["error"]["code"], -32030, "interrupted during approval: {reply}");
}

#[tokio::test]
async fn a_text_interrupt_settles_a_live_disconnect_without_automatic_retry() {
    check_end_after_interrupt("it-net", "net-fail-on-cancel", false, false).await;
}

#[tokio::test]
async fn a_text_interrupt_settles_a_live_end_turn_after_cancel() {
    check_end_after_interrupt("it-end", "cancel-ends-turn", false, false).await;
}

#[tokio::test]
async fn a_text_interrupt_settles_a_disconnect_after_adoption() {
    check_end_after_interrupt("it-net-muted", "", true, false).await;
}

#[tokio::test]
async fn an_adopted_person_stop_prevents_retry_after_a_disconnect() {
    check_end_after_interrupt("it-net-stop", "", true, true).await;
}

#[tokio::test]
async fn a_text_interrupt_prevents_auth_failover_from_replaying_the_prompt() {
    check_end_after_interrupt("it-auth", "auth-fail-on-cancel", false, false).await;
}

async fn check_end_after_interrupt(tag: &str, text: &str, adopt: bool, stop: bool) {
    let mut daemon = Daemon::new(tag, "approve-all");
    daemon.sigterm();
    if stop {
        daemon.key = Some(PROVEN_KEY.to_owned());
    }
    let mut config = json!({"harnesses":{"fake":{"argv":["python3",FAKE]}},"defaultHarness":"fake","permissionPolicy":"approve-all","autoResumeDelaysMs":[10000]});
    if text == "auth-fail-on-cancel" {
        config["harnesses"]["fake"]["fallback"] = json!("fake-fallback");
        config["harnesses"]["fake-fallback"] =
            json!({"argv":["/usr/bin/env","FAKE_FALLBACK=1","python3",FAKE]});
    }
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let gate = daemon.home.join("release-disconnect");
    let text = if adopt {
        make_fifo(&gate);
        format!("hold-yield: {}", gate.display())
    } else {
        text.to_owned()
    };
    let mut speaker = daemon.rpc().await;
    speaker.send("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":text}],"_meta":{"acpmux":{"promptId":"ch-interrupt"}}})).await;
    daemon.wait_event(&session, "streaming text", |e| chunk(e, "running"));
    let mut client = daemon.rpc().await;
    if stop {
        prove(&mut client).await;
        client.call("session/cancel", json!({"sessionId":session})).await;
    } else {
        let start = std::time::Instant::now();
        loop {
            let info = client.call("_acpmux/info", json!({"sessionId":session})).await;
            let reply=client.reply("session/cancel",json!({"sessionId":session,"_meta":{"acpmux":{"ifTextAtRevision":info["lastSeq"]}}})).await;
            if reply["result"]["accepted"] == true {
                break;
            }
            assert_eq!(reply["error"]["code"], -32030, "{reply}");
            assert!(start.elapsed() < Duration::from_secs(5), "{reply}");
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    }
    if adopt {
        daemon.wait_event(&session, "agent received cancel", |e| chunk(e, "received-yield"));
        daemon.sigterm();
        drop(client);
        drop(speaker);
        daemon.start();
        daemon.wait_event(&session, "adopted", |e| e["kind"] == "host_adopted");
        until_turn_restored(&daemon, &session).await;
        std::fs::write(gate, b"disconnect").unwrap();
    }
    let result = daemon.wait_event(&session, "ended", |e| e["kind"] == "turn_result");
    let mut reader = daemon.rpc().await;
    let _ = reader.call("_acpmux/info", json!({"sessionId":session})).await;
    let history = daemon.events(&session);
    assert!(
        !history.iter().any(|e| e["kind"] == "auto_resume_scheduled"),
        "scheduled the old turn after Stop: {result}"
    );
    assert_eq!(result["msg"]["status"], "cancelled", "{result}");
    assert!(!history.iter().any(|e| e["kind"] == "failover"), "interrupted turn failed over");
    assert_eq!(
        history.iter().filter(|e| e["dir"] == "out" && e["kind"] == "session/prompt").count(),
        1
    );
    assert_eq!(result["msg"]["textYield"] == true, !stop, "{result}");
    assert_eq!(history.iter().filter(|e| e["kind"] == "turn_result").count(), 1);
}

#[tokio::test]
async fn a_recovered_stop_only_hits_its_exact_running_prompt() {
    let (daemon, session, _gate, _) =
        adopted_after("it-stop-prompt", "tool-then-cancel", |e| e["kind"] == "tool_call").await;
    let mut client = daemon.rpc().await;
    let events = daemon.events(&session);
    let prompt = events.iter().find(|e| e["kind"] == "turn_started").unwrap()["msg"]["promptId"]
        .as_str()
        .unwrap();
    assert!(!prompt.is_empty());
    let stop = |id: &str| json!({"sessionId":session,"_meta":{"acpmux":{"ifRunningPromptId":id}}});

    // A stale Stop survives a restart but has no authority over this tool.
    let stale = client.reply("session/cancel", stop("unrelated")).await;
    assert_eq!(stale["result"]["accepted"], true, "{stale}");
    let mut mixed = stop(prompt);
    mixed["_meta"]["acpmux"]["ifTextAtRevision"] = json!(2);
    let mut prefix = stop(prompt);
    prefix["sessionId"] = json!(&session[..session.len() - 1]);
    for invalid in [stop(""), mixed, prefix] {
        let reply = client.reply("session/cancel", invalid).await;
        assert_eq!(reply["error"]["code"], -32602, "{reply}");
    }
    assert!(
        !daemon
            .events(&session)
            .iter()
            .any(|e| e["kind"] == "stopping" || e["kind"] == "turn_result")
    );
    let reply = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let reply = client.reply("session/cancel", stop(prompt)).await;
            if reply["error"]["code"] != -32030 {
                break reply;
            }
            assert!(
                !daemon
                    .events(&session)
                    .iter()
                    .any(|e| e["kind"] == "prompt_stop_requested" || e["kind"] == "stopping")
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("settled opening prompt");
    assert_eq!(reply["result"]["accepted"], true, "{reply}");
    let result =
        daemon.wait_event(&session, "matched prompt was stopped", |e| e["kind"] == "turn_result");
    assert!(result.to_string().contains("cancelled"), "{result}");
    assert_eq!(result["msg"]["stopCause"], "requested", "{result}");
    client.call("_acpmux/kill", json!({"sessionId":session})).await;
}

#[tokio::test]
async fn a_recovered_stop_during_adoption_requires_a_retry() {
    let mut daemon = Daemon::new("exact-adopt", "approve-all");
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    rpc.send("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"tool-hang"}],"_meta":{"acpmux":{"promptId":"p-adopting"}}})).await;
    daemon.wait_event(&session, "started", |e| e["kind"] == "tool_call");
    daemon.sigterm();
    drop(rpc);
    daemon.env = vec![("ACPMUX_TEST_ADOPT_HOLD_MS".into(), "3000".into())];
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let request =
        json!({"sessionId":session,"_meta":{"acpmux":{"ifRunningPromptId":"p-adopting"}}});
    assert!(!daemon.events(&session).iter().any(|e| e["kind"] == "host_adopted"));
    let early = rpc.reply("session/cancel", request.clone()).await;
    assert_eq!(early["error"]["code"], -32030, "{early}");
    daemon.wait_event(&session, "reconnected", |e| e["kind"] == "host_adopted");
    until_turn_restored(&daemon, &session).await;
    // A restored turn may be visible briefly before adoption relinquishes its lease.
    let accepted = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let reply = rpc.reply("session/cancel", request.clone()).await;
            if reply["error"]["code"] != -32030 {
                break reply;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("adoption finished");

    assert_eq!(accepted["result"]["accepted"], true, "{accepted}");
    let result = daemon.wait_event(&session, "cancelled", |e| e["kind"] == "turn_result");
    assert!(result.to_string().contains("cancelled"), "{result}");
    rpc.call("_acpmux/kill", json!({"sessionId":session})).await;
}

#[tokio::test]
async fn a_recovered_stop_cannot_accept_an_outstanding_file_write() {
    let daemon = Daemon::new("exact-ask", "ask");
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    rpc.send("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"fswrite: held.txt"}],"_meta":{"acpmux":{"promptId":"p-write"}}})).await;
    daemon.wait_event(&session, "file permission", |e| e["kind"] == "permission_request");
    let mut control = daemon.rpc().await;
    let stop = control
        .reply(
            "session/cancel",
            json!({"sessionId":session,"_meta":{"acpmux":{"ifRunningPromptId":"p-write"}}}),
        )
        .await;
    assert_eq!(stop["error"]["code"], -32030, "{stop}");
    assert!(
        !daemon
            .events(&session)
            .iter()
            .any(|e| e["kind"] == "prompt_stop_requested" || e["kind"] == "stopping")
    );
    assert!(!daemon.home.join("held.txt").exists());
    control.call("_acpmux/kill", json!({"sessionId":session})).await;
}

async fn stop_exact(daemon: &Daemon, session: &str) {
    let mut control = daemon.rpc().await;
    let stop = json!({"sessionId":session,"_meta":{"acpmux":{"ifRunningPromptId":"exact"}}});
    let reply = tokio::time::timeout(Duration::from_secs(4), async {
        loop {
            let reply = control.reply("session/cancel", stop.clone()).await;
            if reply["error"]["code"] != -32030 {
                break reply;
            }
            assert!(
                !daemon
                    .events(session)
                    .iter()
                    .any(|e| e["kind"] == "stopping" || e["kind"] == "prompt_stop_requested")
            );
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("the prompt remained busy");
    assert_eq!(reply["result"]["accepted"], true, "{reply}");
}

#[tokio::test]
async fn a_recovered_stop_still_ends_a_deaf_agent_after_a_second_restart() {
    let mut daemon = Daemon::new("exact-deaf", "approve-all");
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client.send("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"silent-through-cancel"}],"_meta":{"acpmux":{"promptId":"exact"}}})).await;
    daemon.wait_event(&session, "tool", |e| e["kind"] == "tool_call");
    daemon.sigkill();
    drop(client);
    daemon.start();
    daemon.wait_event(&session, "first adoption", |e| e["kind"] == "host_adopted");
    stop_exact(&daemon, &session).await;
    daemon.sigkill();
    daemon.start();
    let result =
        daemon.wait_event(&session, "escalation after restart", |e| e["kind"] == "turn_result");
    assert!(result.to_string().contains("cancelled"), "{result}");
    assert_eq!(daemon.events(&session).iter().filter(|e| e["kind"] == "stopping").count(), 1);
    daemon.rpc().await.call("_acpmux/kill", json!({"sessionId":session})).await;
}

#[tokio::test]
async fn a_recovered_stop_after_a_receipted_claude_steer_is_available() {
    let mut daemon = Daemon::claude_steering("exact-steer");
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client.send("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"until-cancel"}],"_meta":{"acpmux":{"promptId":"exact"}}})).await;
    daemon.wait_event(&session, "running", |e| chunk(e, "running"));
    let tell=daemon.rpc().await.call("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"a tell"}],"_meta":{"acpmux":{"steer":true}}})).await;
    assert_eq!(tell["stopReason"], "steered", "{tell}");
    daemon.sigterm();
    drop(client);
    daemon.start();
    daemon.wait_event(&session, "adoption", |e| e["kind"] == "host_adopted");
    stop_exact(&daemon, &session).await;
    let result = daemon.wait_event(&session, "cancelled", |e| e["kind"] == "turn_result");
    assert!(result.to_string().contains("cancelled"), "{result}");
    daemon.rpc().await.call("_acpmux/kill", json!({"sessionId":session})).await;
}

#[tokio::test]
async fn a_recovered_stop_denies_a_write_read_before_an_early_prompt_response() {
    let daemon =
        Daemon::with_env("exact-delay", "approve-all", &[("ACPMUX_TEST_UPDATE_DELAY_MS", "450")]);
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client.send("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"write-at-cancel"}],"_meta":{"acpmux":{"promptId":"exact"}}})).await;
    daemon.wait_event(&session, "running", |e| chunk(e, "running"));
    stop_exact(&daemon, &session).await;
    let answer = daemon.wait_event(&session, "write answer", |e| {
        e["dir"] == "out" && e["msg"]["id"] == "last-write"
    });
    assert!(!daemon.home.join("late.txt").exists(), "{answer}");
    assert!(answer["msg"]["error"].is_object(), "{answer}");
    let result = daemon.wait_event(&session, "cancelled", |e| e["kind"] == "turn_result");
    assert!(result.to_string().contains("cancelled"), "{result}");
    let next = daemon
        .rpc()
        .await
        .call(
            "session/prompt",
            json!({"sessionId":session,"prompt":[{"type":"text","text":"fswrite: following.txt"}]}),
        )
        .await;
    assert_eq!(next["stopReason"], "end_turn", "{next}");
    assert_eq!(std::fs::read_to_string(daemon.home.join("following.txt")).unwrap(), "ok\n");
    assert!(!daemon.home.join("late.txt").exists());
    daemon.rpc().await.call("_acpmux/kill", json!({"sessionId":session})).await;
}

#[tokio::test]
async fn a_recovered_stop_denies_a_write_replayed_before_the_open_turn() {
    let mut daemon = Daemon::new("stop-replay", "approve-all");
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client.send("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"write-while-detached"}],"_meta":{"acpmux":{"promptId":"exact"}}})).await;
    daemon.wait_event(&session, "running", |e| chunk(e, "running"));
    stop_exact(&daemon, &session).await;
    daemon.sigkill();
    drop(client);
    std::fs::write(daemon.home.join("offline"), b"go").unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while !daemon.home.join("emitted").exists() {
        assert!(Instant::now() < deadline, "host did not emit while offline");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    daemon.start();
    let answer = daemon.wait_event(&session, "offline write answer", |e| {
        e["dir"] == "out" && e["msg"]["id"] == "offline-write"
    });
    assert!(answer["msg"]["error"].is_object(), "{answer}");
    assert!(!daemon.home.join("offline.txt").exists());
    daemon.rpc().await.call("_acpmux/kill", json!({"sessionId":session})).await;
}

#[tokio::test]
async fn a_recovered_stop_after_an_injected_extension_steer_is_available() {
    let mut daemon = Daemon::claude_steering_with(
        "stop-injected",
        &[
            "FAKE_CLAUDE_STEER=0",
            "FAKE_CODEX_STEER=1",
            "FAKE_AGENT_NAME=@agentclientprotocol/codex-acp",
            "FAKE_AGENT_VERSION=2.4.0",
        ],
    );
    let session = new_session(&daemon).await;
    let mut client = daemon.rpc().await;
    client.send("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"slow-stop"}],"_meta":{"acpmux":{"promptId":"exact"}}})).await;
    daemon.wait_event(&session, "running", |e| chunk(e, "turn: slow-stop"));
    let tell=daemon.rpc().await.call("session/prompt",json!({"sessionId":session,"prompt":[{"type":"text","text":"adjust"}],"_meta":{"acpmux":{"steer":true}}})).await;
    assert_eq!(tell["stopReason"], "steered", "{tell}");
    daemon.wait_event(&session, "injected", |e| {
        e["dir"] == "in" && e["msg"]["result"]["outcome"] == "injected"
    });
    daemon.sigterm();
    drop(client);
    daemon.start();
    daemon.wait_event(&session, "adoption", |e| e["kind"] == "host_adopted");
    stop_exact(&daemon, &session).await;
    let result = daemon.wait_event(&session, "cancelled", |e| e["kind"] == "turn_result");
    assert!(result.to_string().contains("cancelled"), "{result}");
    daemon.rpc().await.call("_acpmux/kill", json!({"sessionId":session})).await;
}
