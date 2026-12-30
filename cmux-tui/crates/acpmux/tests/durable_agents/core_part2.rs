use super::*;

/// A queued prompt's images come back with the queue after an update restart (Leo, 2026-10-21):
/// its row lists them and reads them back, and the agent gets them when it runs.
#[tokio::test]
async fn a_queued_prompts_images_survive_an_update_restart() {
    queued_images_survive_restart("qimg", None, "two shots", &[0, 1]).await;
}

/// An edited queued prompt comes back after an update restart with the images its edit kept:
/// a text edit keeps both, and an edit that names one keeps that one.
#[tokio::test]
async fn an_edited_queued_prompts_images_survive_an_update_restart() {
    let text = Some(json!({"text": "two shots, edited"}));
    queued_images_survive_restart("qimg-text", text, "two shots, edited", &[0, 1]).await;
    let second = shots()[1].1.clone();
    let one = Some(json!({"text": "the second shot", "images": [second]}));
    queued_images_survive_restart("qimg-one", one, "the second shot", &[1]).await;
}

/// A queue reordered and edited (`_acpmux/queue_edit`) comes back that way after a crash.
#[tokio::test]
async fn queue_ops_edits_survive_a_daemon_crash() {
    let mut daemon = Daemon::new("qedit", "approve-all");
    let (session, gate, mut client) = gated_turn_without_host(&daemon).await;
    for (id, text) in [("q-1", "one"), ("q-2", "two")] {
        client
            .send(
                "session/prompt",
                json!({"sessionId": session, "prompt": [{"type": "text", "text": text}], "_meta": {"acpmux": {"promptId": id}}}),
            )
            .await;
        daemon.wait_event(&session, "queued record", |e| {
            e["kind"] == "queued" && e["msg"]["promptId"] == id
        });
    }
    let mut rpc = daemon.rpc().await;
    let edit = |op: &str, id: &str, extra: Value| {
        let mut p = json!({"sessionId": session, "promptId": id, "op": op});
        p.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
        p
    };
    rpc.call("_acpmux/queue_edit", edit("move", "q-2", json!({"index": 0}))).await;
    rpc.call("_acpmux/queue_edit", edit("update", "q-1", json!({"text": "one edited"}))).await;

    daemon.sigkill();
    drop((client, rpc));
    daemon.start();

    let mut rpc = daemon.rpc().await;
    let attached = rpc.call("_acpmux/attach", json!({"sessionId": session, "limit": 0})).await;
    let queue = attached["session"]["queue"].as_array().expect("queue").clone();
    let ids: Vec<&str> = queue.iter().filter_map(|q| q["promptId"].as_str()).collect();
    assert_eq!(ids, ["q-2", "q-1"], "the order did not survive: {attached:#}");
    assert_eq!(queue[1]["prompt"], "one edited", "the edit did not survive: {attached:#}");
    std::fs::write(&gate, b"go").unwrap();
    daemon.wait_event(&session, "the edited prompt's answer", |e| chunk(e, "echo: one edited"));
    let events = daemon.events(&session);
    let order: Vec<&str> = events
        .iter()
        .filter(|e| e["kind"] == "user_message")
        .filter_map(|e| e["msg"]["promptId"].as_str())
        .filter(|id| id.starts_with("q-"))
        .collect();
    assert_eq!(order, ["q-2", "q-1"]);
}

/// A queued prompt that left the queue for its turn (`dequeued`) when the daemon died, before
/// its turn started, runs once after the restart: a client that resends it gets its real
/// outcome, not `interrupted`. `ACPMUX_TEST_EXIT_AFTER_DEQUEUE` stops the first daemon there.
#[tokio::test]
async fn a_dequeued_prompt_survives_a_daemon_crash() {
    let seam = [("ACPMUX_TEST_EXIT_AFTER_DEQUEUE", "1")];
    let mut daemon = Daemon::with_env("qdeq", "approve-all", &seam);
    let (session, gate, mut client) = gated_turn_without_host(&daemon).await;
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "after the gate"}], "_meta": {"acpmux": {"promptId": "q-1"}}}),
        )
        .await;
    daemon.wait_event(&session, "queued record", |e| {
        e["kind"] == "queued" && e["msg"]["promptId"] == "q-1"
    });
    // The gated turn ends, q-1 leaves the queue for its turn, and the daemon stops there.
    std::fs::write(&gate, b"go").unwrap();
    daemon.wait_exit();
    drop(client);
    let of_q1 = |events: &[Value], kind: &str| {
        events.iter().filter(|e| e["kind"] == kind && e["msg"]["promptId"] == "q-1").count()
    };
    let events = daemon.events(&session);
    assert_eq!(of_q1(&events, "dequeued"), 1, "q-1 never left the queue: {events:#?}");
    assert_eq!(of_q1(&events, "turn_started"), 0, "q-1's turn started before the stop");

    daemon.env.clear();
    daemon.start();
    let mut resend = daemon.rpc().await;
    let resent = resend
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "after the gate"}], "_meta": {"acpmux": {"promptId": "q-1", "resend": true}}}),
        )
        .await;
    let reply = loop {
        let line = tokio::time::timeout(Duration::from_secs(30), resend.lines.next_line())
            .await
            .expect("the resent prompt answered in time")
            .unwrap()
            .expect("daemon closed the socket");
        let v: Value = serde_json::from_str(&line).unwrap();
        if v.get("id") == Some(&json!(resent)) {
            break v;
        }
    };
    assert_eq!(reply["result"]["stopReason"], "end_turn", "q-1 never ran: {reply:#}");
    daemon.wait_event(&session, "q-1's answer", |e| chunk(e, "echo: after the gate"));
    let events = daemon.events(&session);
    assert_eq!(events.iter().filter(|e| chunk(e, "echo: after the gate")).count(), 1);
    assert_eq!(of_q1(&events, "turn_started"), 1, "q-1 ran more than once");
}

/// A restarted daemon whose chat-log load fails still answers. `_acpmux/attach` and prompts wait
/// for that load (#22916); a load that panicked never said it was done, so they waited forever.
/// `ACPMUX_TEST_PANIC_IN_LOAD_LOGS` makes the second daemon's load panic.
#[tokio::test]
async fn attach_and_prompts_survive_a_failed_log_load() {
    let mut daemon = Daemon::new("lpanic", "approve-all");
    let session = new_session(&daemon).await;
    daemon.sigterm();
    daemon.env = vec![("ACPMUX_TEST_PANIC_IN_LOAD_LOGS".into(), "1".into())];
    daemon.start();

    let mut rpc = daemon.rpc().await;
    // `Rpc::reply` waits 30 s at most: a hang fails here.
    let attached = rpc.call("_acpmux/attach", json!({"sessionId": session, "limit": 0})).await;
    assert!(
        attached["session"]["queue"].is_array(),
        "attach answered without the session: {attached:#}"
    );
    let answered = rpc
        .call("session/prompt", json!({"sessionId": session, "prompt": [{"type": "text", "text": "after the failed load"}]}))
        .await;
    assert_eq!(answered["stopReason"], "end_turn", "the prompt did not run: {answered:#}");
    daemon.wait_event(&session, "the prompt's answer", |e| chunk(e, "echo: after the failed load"));
}

/// A message's provenance (`_meta.acpmux.provenance`, cx-55d27) stays with its queued prompt
/// across a daemon crash: the rebuilt prompt's `user_message` still names the agent that sent it.
#[tokio::test]
async fn a_queued_prompt_keeps_its_provenance_across_a_daemon_crash() {
    let mut daemon = Daemon::new("qprov", "approve-all");
    // The queue path before the inbox (`hub/inbox.rs`): an agent message that still queues.
    daemon.sigterm();
    std::fs::write(
        daemon.home.join("config.json"),
        json!({"harnesses": {"fake": {"argv": ["python3", FAKE]}}, "defaultHarness": "fake", "permissionPolicy": "approve-all", "agentInbox": false}).to_string(),
    )
    .unwrap();
    daemon.start();
    let (session, gate, mut client) = gated_turn_without_host(&daemon).await;
    let provenance = json!({"kind": "agent_message", "from": "acp:sender-1", "to": format!("acp:{session}"),
                            "msgId": "msg-1", "threadId": "thread-1"});
    client
        .send(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "from builder"}],
                   "_meta": {"acpmux": {"promptId": "q-prov", "provenance": provenance}}}),
        )
        .await;
    let queued = daemon.wait_event(&session, "queued record", |e| {
        e["kind"] == "queued" && e["msg"]["promptId"] == "q-prov"
    });
    // The daemon says what it knows beside what the sender gave: a local process proved no
    // sender (`prompt_provenance::observed`).
    let mut provenance = provenance;
    provenance["verified"] = json!(false);
    provenance["transport"] = json!("unix");
    assert_eq!(queued["msg"]["_meta"]["provenance"], provenance, "{queued:#}");

    daemon.sigkill();
    drop(client);
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let attached = rpc.call("_acpmux/attach", json!({"sessionId": session, "limit": 0})).await;
    assert_eq!(attached["session"]["queued"], 1, "the queue did not survive: {attached:#}");
    std::fs::write(&gate, b"go").unwrap();
    let ran = daemon.wait_event(&session, "the rebuilt prompt's user_message", |e| {
        e["kind"] == "user_message" && e["msg"]["promptId"] == "q-prov"
    });
    assert_eq!(ran["msg"]["_meta"]["provenance"], provenance, "{ran:#}");
}

/// A narrower policy set on a chat whose agent runs in a host the restarted daemon has not
/// reached yet moves that agent out of full access. Its host is running, so the chat is not
/// stopped: saving the mode for the next start never reached the agent, because reaching the
/// host again (`readopt`) replays nothing, and the agent kept `bypassPermissions`.
#[tokio::test]
async fn a_narrower_policy_reaches_an_agent_whose_host_is_not_adopted_yet() {
    let mut daemon = Daemon::new("polhost", "approve-all");
    daemon.sigterm();
    let control_log = daemon.home.join("control.log");
    std::fs::write(
        daemon.home.join("config.json"),
        json!({"harnesses": {"cmux": {"argv": ["python3", FAKE_CLAUDE], "kind": "claude-stdio", "env": {"FAKE_CLAUDE_CONTROL_LOG": control_log}}}, "defaultHarness": "cmux", "permissionPolicy": "approve-all", "defaultPermissionMode": "fullAccess"}).to_string(),
    )
    .unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let reply = rpc
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]}),
        )
        .await;
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    let harness = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness), "the agent did not outlive the daemon");
    let meta: Value =
        serde_json::from_slice(&std::fs::read(daemon.saved_meta_path(&session)).unwrap()).unwrap();
    assert_eq!(meta["modes"]["currentModeId"], "bypassPermissions", "{meta:#}");
    let _ = std::fs::remove_file(&control_log);
    // The host is adopted only after the chat logs load: the policy comes before that.
    daemon.env = vec![("ACPMUX_TEST_DELAY_LOAD_LOGS_MS".into(), "3000".into())];
    daemon.start();
    let mut rpc = daemon.rpc().await;
    rpc.call("_acpmux/set_policy", json!({"sessionId": session, "policy": "ask"})).await;
    let reply = rpc
        .call(
            "session/prompt",
            json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]}),
        )
        .await;
    assert_eq!(reply["stopReason"], "end_turn", "{reply}");
    assert!(alive(harness), "a second agent replaced the hosted one");
    let sent = std::fs::read_to_string(&control_log).unwrap_or_default();
    assert!(
        sent.lines().any(|l| l == "set_permission_mode"),
        "the hosted agent was never moved out of full access: {sent:?}"
    );
}

/// Leo, 2026-11-12: "it took well over 90 seconds to start anything... everything waits on
/// everything". A new chat waits for what an agent start needs (the login environment, the
/// catalog, the launcher checks), never for the agent hosts' adoption: here adoption is held 8 s
/// (`ACPMUX_TEST_ADOPT_HOLD_MS`, as one host whose hello never comes holds it), and the new chat
/// answers well inside that.
#[tokio::test]
async fn a_new_chat_does_not_wait_for_adoption() {
    const HOLD: Duration = Duration::from_secs(8);
    let hold = HOLD.as_millis().to_string();
    let daemon = Daemon::with_env("nogate", "approve-all", &[("ACPMUX_TEST_ADOPT_HOLD_MS", &hold)]);
    let started = Instant::now();
    let session = new_session(&daemon).await;
    assert!(!session.is_empty());
    assert!(
        started.elapsed() < HOLD / 2,
        "session/new waited {:?} for the agent hosts' adoption",
        started.elapsed()
    );
}

/// `_acpmux/info` with `waitLogs: false` answers while a restarted daemon still reads the chat
/// logs, and says so (`logsLoading`). The app daemon's callers give info 2 s (cmux-tui-core
/// `agent_message_acpmux.rs`, `agent_session_link.rs`) and read only what the session list
/// holds; a large log store takes longer to read. Without the flag info still waits for the
/// chat's log (#22916), which it reads itself instead of waiting for every other chat's
/// (`hub/log_load.rs`). `ACPMUX_TEST_DELAY_LOAD_LOGS_MS` holds the second daemon's log load.
#[tokio::test]
async fn info_answers_while_the_chat_logs_load() {
    const HOLD: Duration = Duration::from_secs(6);
    let mut daemon = Daemon::new("ilogs", "approve-all");
    let session = new_session(&daemon).await;
    daemon.sigterm();
    daemon.env = vec![("ACPMUX_TEST_DELAY_LOAD_LOGS_MS".into(), HOLD.as_millis().to_string())];
    let started = Instant::now();
    daemon.start();

    let mut rpc = daemon.rpc().await;
    let early = tokio::time::timeout(
        Duration::from_secs(2),
        rpc.call("_acpmux/info", json!({"sessionId": session, "waitLogs": false})),
    )
    .await
    .expect("_acpmux/info {waitLogs: false} answered within 2 s while the logs load");
    assert_eq!(early["sessionId"], session.as_str(), "{early:#}");
    assert_eq!(early["logsLoading"], true, "info did not say the logs are loading: {early:#}");
    assert!(early["transferBlocked"].is_null(), "unread history grants no authority: {early:#}");

    let waited = rpc.call("_acpmux/info", json!({"sessionId": session})).await;
    assert!(started.elapsed() < HOLD, "info waited for the whole log load: {waited:#}");
    assert_eq!(waited["logsLoading"], false, "info answered before its log was read: {waited:#}");
    assert_eq!(waited["transferBlocked"], false, "{waited:#}");
}

/// Review 31 of #23322: a switch into full access that MDM's off overtook stops the agent within a
/// bound, also when its host never takes the terminate (its link stopped reading; the debug seam
/// `ACPMUX_TEST_STALL_HOST_TERMINATE`). The host is then ended by its nonce, and the switch answers.
#[tokio::test]
async fn a_full_access_stop_is_bounded_when_the_host_never_takes_the_terminate() {
    const KEY: &str = "7a0e1f2a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6";
    let mut daemon =
        Daemon::with_env("stallterm", "ask", &[("ACPMUX_TEST_STALL_HOST_TERMINATE", "1")]);
    daemon.sigterm();
    daemon.key = Some(KEY.to_owned());
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_PLAN_MODE": "1",
                      "FAKE_FULL_ACCESS": "1", "FAKE_SET_MODE_DELAY_MS": "1500"}});
    let config =
        json!({"harnesses": {"fake": fake}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    // The person: only they set a mode that does not ask (`hub/person.rs`).
    let mut rpc = daemon.rpc().await;
    let init = rpc.call("initialize", json!({"protocolVersion": 1})).await;
    let challenge = &init["_meta"]["acpmux"]["personChallenge"];
    let proof = acpmux::hub::person::person_proof(
        KEY,
        acpmux::hub::person::TRANSPORT_UNIX,
        challenge["nonce"].as_str().unwrap_or_else(|| panic!("{init}")),
        challenge["connection"].as_str().unwrap(),
    )
    .unwrap();
    let proven = rpc.call("_acpmux/person_prove", json!({"proof": proof})).await;
    assert_eq!(proven["person"], true, "{proven}");
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    rpc.call("session/set_mode", json!({"sessionId": session, "modeId": "build"})).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    // The switch passes both checks, then waits 1.5 s on the harness; the push lands then.
    let switch = tokio::spawn(async move {
        rpc.reply("session/set_mode", json!({"sessionId": session, "modeId": "full-access"})).await
    });
    tokio::time::sleep(Duration::from_millis(400)).await;
    let off = json!({"enabled": true, "discovery": false, "roots": [], "managedRoots": [],
                     "allowFullAccess": false, "allowFullAccessManaged": true});
    let pushed = daemon.rpc().await.call("_acpmux/chat_settings", off).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let r = tokio::time::timeout(Duration::from_secs(20), switch)
        .await
        .expect("the stop waited on a host that never takes the terminate")
        .unwrap();
    assert_eq!(r["error"]["data"]["reason"], "full_access_off", "{r}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the full-access agent ran on after its host ignored the terminate"
    );
}

/// A restart's detach ends its agent within a bound, also when its host never takes the terminate
/// (its link stopped reading; the debug seam `ACPMUX_TEST_STALL_HOST_TERMINATE`). The host is then
/// ended by its nonce. Before, the detach held the session's agent slot for good, and
/// `_acpmux/status`, which reads every slot, never answered.
#[tokio::test]
async fn a_detach_is_bounded_when_the_host_never_takes_the_terminate() {
    let env = [("ACPMUX_TEST_STALL_HOST_TERMINATE", "1")];
    let fake = json!({"argv": ["python3", FAKE]});
    let (daemon, mut rpc) = proven_daemon("stalldetach", fake, &env).await;
    let session = new_session(&daemon).await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    let mut restarter = daemon.rpc().await;
    prove(&mut restarter).await;
    let named = session.clone();
    let restart = tokio::spawn(async move {
        restarter.reply("_acpmux/sessions/restart_harness", json!({"sessions": [named]})).await
    });
    // The restart's detach holds the agent slot by now.
    tokio::time::sleep(Duration::from_millis(500)).await;
    let status =
        tokio::time::timeout(Duration::from_secs(10), rpc.call("_acpmux/status", json!({})))
            .await
            .expect("status waited on a detach whose host never takes the terminate");
    assert!(status["pid"].is_number(), "{status}");
    let r = tokio::time::timeout(Duration::from_secs(20), restart)
        .await
        .expect("the restart waited on a host that never takes the terminate")
        .unwrap();
    assert!(r["error"].is_null(), "{r}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the agent ran on after its host ignored the terminate"
    );
    daemon.wait_event(&session, "host_ended", |e| e["kind"] == "host_ended");
}

/// A session closed while its host never takes the terminate: the close ends the host by its
/// nonce, so no agent runs on behind a session that reads closed.
#[tokio::test]
async fn a_close_ends_the_agent_when_the_host_never_takes_the_terminate() {
    let env = [("ACPMUX_TEST_STALL_HOST_TERMINATE", "1")];
    let fake = json!({"argv": ["python3", FAKE]});
    let (daemon, mut rpc) = proven_daemon("stallclose", fake, &env).await;
    let session = new_session(&daemon).await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    let killed = rpc.reply("_acpmux/kill", json!({"sessionId": session, "purge": false}));
    let r = tokio::time::timeout(Duration::from_secs(20), killed)
        .await
        .expect("the close waited on a host that never takes the terminate");
    assert!(r["error"].is_null(), "{r}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the agent ran on after its session closed"
    );
}

/// A Stop that an agent works through restarts the agent. When its host never takes the
/// terminate, the restart ends the host by its nonce: the stopped agent does not run on, and the
/// agent that starts again is not that same host adopted.
#[tokio::test]
async fn a_stop_restart_ends_the_agent_when_the_host_never_takes_the_terminate() {
    let env = [("ACPMUX_TEST_STALL_HOST_TERMINATE", "1")];
    let fake = json!({"argv": ["python3", FAKE]});
    let (daemon, mut rpc) = proven_daemon("stallstop", fake, &env).await;
    let session = new_session(&daemon).await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    let deaf =
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "deaf-to-cancel"}]});
    rpc.send("session/prompt", deaf).await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    let cancel =
        json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": session}});
    rpc.wr.write_all(format!("{cancel}\n").as_bytes()).await.unwrap();

    // Two cancel graces (10 s and 5 s) pass before the restart, then the host's own end.
    let gone =
        tokio::task::spawn_blocking(move || gone_within(harness_pid, Duration::from_secs(40)));
    assert!(gone.await.unwrap(), "the stopped agent ran on after its restart");
}

/// MDM's off as a push recorded it in start-mode.json, for the next daemon to load.
pub(super) fn record_mdm_off(daemon: &Daemon) {
    let state = daemon.home.join("start-mode.json");
    let mut recorded: Value = std::fs::read(&state)
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_else(|| json!({}));
    recorded["fullAccessManaged"] = json!(false);
    std::fs::write(&state, recorded.to_string()).unwrap();
}

/// The settings push that turns full access off as MDM forces it.
pub(super) fn mdm_off_push() -> Value {
    json!({"enabled": true, "discovery": false, "roots": [], "managedRoots": [],
           "allowFullAccess": false, "allowFullAccessManaged": true})
}

/// A daemon whose profile pins full access (`--yolo`), with `env`, and one chat that ran a turn
/// on it, stopped with its host left running: the daemon, the chat and its host record.
pub(super) async fn left_pinned(tag: &str, env: &[(&str, &str)]) -> (Daemon, String, Value) {
    let mut daemon = Daemon::with_env(tag, "ask", env);
    daemon.sigterm();
    let config = json!({"harnesses": {"fake": {"argv": ["python3", FAKE, "--yolo"]}},
                        "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    let mut rpc = daemon.rpc().await;
    rpc.call("session/prompt", prompt).await;
    let host = daemon.host_record(&session);
    daemon.sigterm();
    drop(rpc);
    assert!(alive(host["harness_pid"].as_i64().unwrap()), "SIGTERM ended the agent");
    (daemon, session, host)
}

/// #23322 (claude-sr2: "an MDM-managed value is an upper bound the user can't override"): a host
/// a restart left running in full access (its profile pins `--yolo`) is not reached again when the
/// next daemon starts with MDM forcing `sessions.allowFullAccess` off (start-mode.json, as a push
/// recorded it): its agent ends and the chat is refused.
#[tokio::test]
async fn a_retained_full_access_host_ends_once_mdm_turns_full_access_off() {
    let (mut daemon, session, host) = left_pinned("mdmoff", &[]).await;
    let harness_pid = host["harness_pid"].as_i64().unwrap();
    record_mdm_off(&daemon);
    daemon.start();
    // Ended at start, before any prompt: startup adoption never resumes it.
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the next daemon adopted the full-access agent under the managed off"
    );
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    let r = rpc.reply("session/prompt", prompt).await;
    assert_eq!(r["error"]["data"]["reason"], "full_access_off", "{r}");
}

/// #23322 review: the same, for a host whose record this build cannot read (another record
/// version): it is not adopted, and under the managed off it ends too (its nonce proves it).
#[tokio::test]
async fn an_unadoptable_full_access_host_ends_once_mdm_turns_full_access_off() {
    let (mut daemon, session, host) = left_pinned("mdmoffbad", &[]).await;
    let record = daemon.home.join("hosts").join(format!("{session}.json"));
    let mut unreadable: Value = serde_json::from_slice(&std::fs::read(&record).unwrap()).unwrap();
    unreadable["record_version"] = json!(99);
    std::fs::write(&record, unreadable.to_string()).unwrap();
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(host["harness_pid"].as_i64().unwrap(), Duration::from_secs(10)),
        "the unadoptable full-access agent ran on under the managed off"
    );
}

/// Review 2 of #26055: a host a restart left whose record this build cannot read is never adopted,
/// so what it runs is not known, though its log says it asks: under MDM's off it ends.
#[tokio::test]
async fn an_unadoptable_host_ends_under_mdm_off_though_its_log_asks() {
    let mut daemon = Daemon::new("mdmunknown", "ask");
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    let record = daemon.home.join("hosts").join(format!("{session}.json"));
    let mut unreadable: Value = serde_json::from_slice(&std::fs::read(&record).unwrap()).unwrap();
    unreadable["record_version"] = json!(99);
    std::fs::write(&record, unreadable.to_string()).unwrap();
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "an unadoptable host ran on under the managed off"
    );
}

/// A chat whose agent asks, stopped with its host left running, and a next daemon that cannot
/// speak to that host (`ACPMUX_TEST_CONTROLLER_PROTOCOL_MAX`: every host refuses it, as a host of
/// a build it cannot speak to does): the daemon (not started), the chat and the harness's pid.
pub(super) async fn left_incompatible(tag: &str) -> (Daemon, String, i64) {
    let mut daemon = Daemon::new(tag, "ask");
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    daemon.env.push(("ACPMUX_TEST_CONTROLLER_PROTOCOL_MAX".into(), "0".into()));
    (daemon, session, harness_pid)
}

/// https://github.com/manaflow-ai/cmux/issues/26337: a host a restart left that refuses this
/// build's protocol is never adopted, so its replay is never read, and what it moved to while no
/// daemon was attached is unknown though its log asks. Under MDM's off it ends (its nonce proves
/// it) instead of running on unjudged.
#[tokio::test]
async fn an_incompatible_host_ends_under_mdm_off_though_its_log_asks() {
    let (mut daemon, _session, harness_pid) = left_incompatible("mdmincompat").await;
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "a host this build cannot speak to ran on unjudged under the managed off"
    );
}

/// https://github.com/manaflow-ai/cmux/issues/26337: with MDM unset, a host this build cannot speak
/// to runs on, unadoptable, as before. An off pushed later still ends it (the adoption hold it
/// left is cut, and nothing this daemon read says what it runs).
#[tokio::test]
async fn an_incompatible_host_runs_on_with_mdm_unset_and_ends_when_mdm_turns_it_off() {
    let (mut daemon, session, harness_pid) = left_incompatible("mdmincompatpush").await;
    daemon.start();
    let mut rpc = daemon.rpc().await;
    rpc.call("_acpmux/status", json!({})).await;
    daemon.wait_event(&session, "host_unadoptable", |e| e["kind"] == "host_unadoptable");
    assert!(alive(harness_pid), "with MDM unset the next daemon ended the agent");
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "a host this build cannot speak to ran on after MDM turned full access off"
    );
}

/// Review 44 of #23322: the argv a start runs is on disk before its agent starts. A chat whose
/// agent ended starts again, for a model pick, on a profile a config reload pinned to `--yolo`;
/// the daemon dies while that agent initializes. Under MDM's off the next daemon ends that host
/// instead of adopting it on the argv the chat was created with. A cold start's folder check
/// (`revive_folder`) saves the chat too, but only when its git read answers within 2 s.
#[tokio::test]
async fn a_host_a_daemon_left_while_it_started_ends_under_mdm_off_by_the_argv_it_ran() {
    let mut daemon = Daemon::new("mdmspawn", "ask");
    let session = new_session(&daemon).await;
    let first = daemon.host_record(&session);
    let mut rpc = daemon.rpc().await;
    // The profile is pinned to full access now; its agent takes 4 s to initialize.
    let pinned =
        json!({"argv": ["python3", FAKE, "--yolo"], "env": {"FAKE_INIT_DELAY_MS": "4000"}});
    let config =
        json!({"harnesses": {"fake": pinned}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    rpc.call("_acpmux/reload_config", json!({})).await;
    // The first agent ends on its own, under a live daemon.
    for pid in [first["harness_pid"].as_i64(), first["host_pid"].as_i64()].into_iter().flatten() {
        // SAFETY: process groups this test's daemon created (its host record).
        unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
        assert!(gone_within(pid, Duration::from_secs(10)), "the first agent did not end");
    }
    tokio::time::sleep(Duration::from_millis(500)).await;
    // A start no prompt asks for (a model pick), so no turn bookkeeping saves the chat first.
    rpc.send("session/set_model", json!({"sessionId": session, "modelId": "m2"})).await;
    // The new host runs; the daemon dies before the agent answers initialize.
    let record = daemon.home.join("hosts").join(format!("{session}.json"));
    let deadline = Instant::now() + Duration::from_secs(3);
    let started = loop {
        let host: Option<Value> =
            std::fs::read(&record).ok().and_then(|b| serde_json::from_slice(&b).ok());
        // The second agent's record: the first one's may still be on disk.
        if let Some(host) =
            host.filter(|h| h["harness_pid"].is_i64() && h["harness_pid"] != first["harness_pid"])
        {
            break host;
        }
        assert!(Instant::now() < deadline, "the second agent never started");
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    let harness_pid = started["harness_pid"].as_i64().unwrap();
    daemon.sigkill();
    drop(rpc);
    assert!(alive(harness_pid), "the daemon's death ended the agent");
    // What the next daemon reads: the argv that agent runs.
    let saved = daemon.saved_meta_path(&session);
    let meta: Value = serde_json::from_slice(&std::fs::read(&saved).unwrap()).unwrap();
    assert!(
        meta["spawnArgv"].as_array().is_some_and(|a| a.iter().any(|v| v == "--yolo")),
        "the argv the agent runs was not saved before it started: {}",
        meta["spawnArgv"]
    );

    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the next daemon adopted the --yolo agent on the argv its chat was created with"
    );
}

/// Review 51 of #23322: a host a restart left in full access whose end by its nonce fails (the
/// debug seam `ACPMUX_TEST_HOST_END_FAILS`) is never reached again under MDM's off. What says it
/// runs in full access stays, and each prompt is refused while that host may still run.
#[tokio::test]
async fn a_full_access_host_whose_end_failed_is_never_reached_under_mdm_off() {
    let env = [("ACPMUX_TEST_HOST_END_FAILS", "1")];
    let (mut daemon, session, host) = left_pinned("mdmendfail", &env).await;
    record_mdm_off(&daemon);
    daemon.start();
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    for attempt in 0..2 {
        let r = rpc.reply("session/prompt", prompt.clone()).await;
        assert_eq!(
            r["error"]["data"]["reason"], "full_access_off",
            "attempt {attempt}: a full-access agent whose end failed was reached again: {r}"
        );
    }
    assert!(alive(host["harness_pid"].as_i64().unwrap()), "the seam did not keep the host running");
    for pid in [host["harness_pid"].as_i64(), host["host_pid"].as_i64()].into_iter().flatten() {
        // SAFETY: process groups this test's daemon created (its host record).
        unsafe { libc::killpg(pid as i32, libc::SIGKILL) };
    }
}

/// Review 66 of #23322: an end that cannot read the host records (the debug seam
/// `ACPMUX_TEST_HOST_RECORDS_FAIL_FILE`) has not proven the host gone, so what says it runs in
/// full access stays and the next off push ends it. The harness moved its mode option to full
/// access, which an end that counts as done scrubs.
#[tokio::test]
async fn an_end_that_could_not_read_the_host_records_is_tried_again() {
    let flag = std::env::temp_dir().join(format!("amd-recfail-{}", std::process::id()));
    let flag_env = flag.to_string_lossy().into_owned();
    let env = [
        ("ACPMUX_TEST_STALL_HOST_TERMINATE", "1"),
        ("ACPMUX_TEST_HOST_RECORDS_FAIL_FILE", flag_env.as_str()),
    ];
    let mut daemon = Daemon::with_env("mdmrecfail", "ask", &env);
    daemon.sigterm();
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_MODE_OPTION": "1"}});
    let config =
        json!({"harnesses": {"fake": fake}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let moved = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-option: full-access"}]});
    rpc.call("session/prompt", moved).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    std::fs::write(&flag, "").unwrap();
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    std::fs::remove_file(&flag).unwrap();
    assert!(alive(harness_pid), "the seams did not keep the first end from working");
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "an end that could not read the host records counted the host as gone"
    );
}

/// Review 1 of #26034: an agent MDM's off ended was ended on purpose: its chat is idle, not
/// disconnected, and its next prompt starts an agent under the bound.
#[tokio::test]
async fn a_chat_whose_agent_mdm_ended_is_idle() {
    let mut daemon = Daemon::new("mdmidle", "ask");
    daemon.sigterm();
    let config = json!({"harnesses": {"fake": {"argv": ["python3", FAKE, "--yolo"]}},
                        "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.call("session/prompt", prompt).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(gone_within(harness_pid, Duration::from_secs(10)), "MDM's off did not end the agent");
    // The agent's exit is read after the push returns.
    tokio::time::sleep(Duration::from_millis(1000)).await;
    let summary = rpc.call("_acpmux/sessions", json!({})).await;
    let entry = summary["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["sessionId"] == session.as_str())
        .cloned()
        .expect("the chat is kept");
    assert_eq!(entry["status"], "idle", "{entry}");
}

/// Review 2 of #26034: a turn in progress when MDM's off ends its agent ends as a stop's does: no
/// continuation runs, and the chat is left idle, not disconnected.
#[tokio::test]
async fn a_turn_mdm_ended_leaves_its_chat_idle() {
    let mut daemon = Daemon::new("mdmturnidle", "ask");
    daemon.sigterm();
    let config = json!({"harnesses": {"fake": {"argv": ["python3", FAKE, "--yolo"]}},
                        "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let mut turn = daemon.rpc().await;
    let held = json!({"sessionId": session,
                      "prompt": [{"type": "text", "text": "hang"}]});
    let prompt = tokio::spawn(async move { turn.reply("session/prompt", held).await });
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(gone_within(harness_pid, Duration::from_secs(10)), "MDM's off did not end the agent");
    let answered = tokio::time::timeout(Duration::from_secs(15), prompt).await;
    assert!(answered.is_ok(), "the turn waited on after MDM ended its agent");
    // A continuation of the cut turn would have started by now.
    tokio::time::sleep(Duration::from_millis(3000)).await;
    let summary = rpc.call("_acpmux/sessions", json!({})).await;
    let entry = summary["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["sessionId"] == session.as_str())
        .cloned()
        .expect("the chat is kept");
    assert_eq!(entry["status"], "idle", "{entry}");
}

/// The chat's status in the daemon's session list.
pub(super) async fn status_of(daemon: &Daemon, session: &str) -> Value {
    let mut rpc = daemon.rpc().await;
    let summary = rpc.call("_acpmux/sessions", json!({})).await;
    let entry = summary["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["sessionId"] == session)
        .cloned()
        .expect("the chat is kept");
    entry["status"].clone()
}

/// Review 3 of #26034: a turn MDM's off cut is not run again on the chat's fallback profile, as
/// a stopped one is not.
#[tokio::test]
async fn a_turn_mdm_ended_is_not_failed_over() {
    let mut daemon = Daemon::new("mdmnofailover", "ask");
    daemon.sigterm();
    let fake = json!({"argv": ["python3", FAKE, "--yolo"], "fallback": "fake-pool"});
    let config = json!({"harnesses": {"fake": fake, "fake-pool": {"argv": ["python3", FAKE]}},
                        "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let mut turn = daemon.rpc().await;
    let held = json!({"sessionId": session,
                      "prompt": [{"type": "text", "text": "hang"}]});
    let prompt = tokio::spawn(async move { turn.reply("session/prompt", held).await });
    tokio::time::sleep(Duration::from_millis(1500)).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(gone_within(harness_pid, Duration::from_secs(10)), "MDM's off did not end the agent");
    let answered = tokio::time::timeout(Duration::from_secs(15), prompt).await;
    let failovers: Vec<Value> =
        daemon.events(&session).into_iter().filter(|e| e["kind"] == "failover").collect();
    assert!(failovers.is_empty(), "the cut turn failed over: {failovers:#?}");
    assert!(answered.is_ok(), "the turn waited on after MDM ended its agent");
}

/// Review 3 of #26034: a turn whose end is under way (its turn already taken) when MDM's off ends
/// its agent leaves the chat idle too. `ACPMUX_TEST_FINISH_HOLD_MS` holds the end there.
#[tokio::test]
async fn a_turn_ending_as_mdm_ends_its_agent_leaves_its_chat_idle() {
    let mut daemon =
        Daemon::with_env("mdmfinishidle", "ask", &[("ACPMUX_TEST_FINISH_HOLD_MS", "6000")]);
    daemon.sigterm();
    let config = json!({"harnesses": {"fake": {"argv": ["python3", FAKE, "--yolo"]}},
                        "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let mut turn = daemon.rpc().await;
    let hello = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hello"}]});
    let prompt = tokio::spawn(async move { turn.reply("session/prompt", hello).await });
    // The agent has answered; the turn's end is held.
    tokio::time::sleep(Duration::from_millis(2500)).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(gone_within(harness_pid, Duration::from_secs(10)), "MDM's off did not end the agent");
    let answered = tokio::time::timeout(Duration::from_secs(15), prompt).await;
    assert!(answered.is_ok(), "the turn's end never finished");
    assert_eq!(status_of(&daemon, &session).await, "idle");
}

/// Review 3 of #26055: a daemon that starts while the host records cannot be read
/// (`ACPMUX_TEST_HOST_RECORDS_FAIL_FILE`) adopts no host, so what a host a restart left kept in its
/// buffer is in no log. That host may also still write a family line the previous daemon handed
/// it (#26241's residual risk), so an off push waits until the records can be read, then ends it.
#[tokio::test]
async fn a_host_left_while_the_host_records_cannot_be_read_ends_once_they_can() {
    let flag = std::env::temp_dir().join(format!("amd-recunknown-{}", std::process::id()));
    let flag_env = flag.to_string_lossy().into_owned();
    let env = [("ACPMUX_TEST_HOST_RECORDS_FAIL_FILE", flag_env.as_str())];
    let mut daemon = Daemon::with_env("mdmrecunknown", "ask", &env);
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
    let push = tokio::spawn(async move { rpc.call("_acpmux/chat_settings", mdm_off_push()).await });
    tokio::time::sleep(Duration::from_secs(3)).await;
    assert!(!push.is_finished(), "an off push returned while a host the records hid ran on");
    assert!(alive(harness_pid), "the agent ended while the records could not be read");
    std::fs::remove_file(&flag).unwrap();
    let pushed = tokio::time::timeout(Duration::from_secs(30), push).await.unwrap().unwrap();
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "a host left while the records could not be read ran on once they could"
    );
}

/// #23322 review: the same, for a harness that declares no modes and moved itself into full access
/// (`bypassPermissions`) while the daemon allowed it: the next daemon, under MDM's off, reads that
/// mode back from the log and ends the host instead of adopting it.
#[tokio::test]
async fn a_retained_host_that_moved_itself_into_full_access_ends_once_mdm_turns_it_off() {
    let mut daemon = Daemon::new("mdmoffself", "ask");
    daemon.sigterm();
    std::fs::write(
        daemon.home.join("config.json"),
        json!({"harnesses": {"fake": {"argv": ["python3", FAKE], "env": {"FAKE_NO_MODES": "1"}}}, "defaultHarness": "fake", "permissionPolicy": "ask"}).to_string(),
    )
    .unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let moved = json!({"sessionId": session, "prompt": [{"type": "text", "text": "set-mode: bypassPermissions"}]});
    rpc.call("session/prompt", moved).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();

    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    record_mdm_off(&daemon);
    daemon.start();

    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the next daemon adopted an agent that had moved itself into full access"
    );
}

/// A daemon whose harness declares no modes, with one chat whose harness moved itself into full
/// access (`bypassPermissions`) and then ran `then`, stopped with its host left running: the
/// daemon, the chat and the harness's pid.
pub(super) async fn left_in_bypass(tag: &str, then: Option<&str>) -> (Daemon, String, i64) {
    let mut daemon = Daemon::new(tag, "ask");
    daemon.sigterm();
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_NO_MODES": "1"}});
    let config =
        json!({"harnesses": {"fake": fake}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    for text in std::iter::once("set-mode: bypassPermissions").chain(then) {
        let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": text}]});
        rpc.call("session/prompt", prompt).await;
    }
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    (daemon, session, harness_pid)
}

/// Review 27 of #23322: a host the next daemon adopted with MDM unset, whose harness had moved
/// itself into full access without declaring modes, ends when the off is pushed later. That
/// daemon learnt the mode only from the log, which the push reads too.
#[tokio::test]
async fn an_adopted_host_that_moved_itself_into_full_access_ends_when_mdm_turns_it_off() {
    let (mut daemon, _session, harness_pid) = left_in_bypass("mdmpush", None).await;
    daemon.start();
    let mut rpc = daemon.rpc().await;
    rpc.call("_acpmux/status", json!({})).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(alive(harness_pid), "the next daemon ended the agent before the push");
    let off = json!({"enabled": true, "discovery": false, "roots": [], "managedRoots": [],
                     "allowFullAccess": false, "allowFullAccessManaged": true});
    let pushed = rpc.call("_acpmux/chat_settings", off).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the adopted agent in bypassPermissions ran on after MDM turned full access off"
    );
}

/// Review 67 of #23322: host records that cannot be read when the off is pushed (the debug seam
/// `ACPMUX_TEST_HOST_RECORDS_FAIL_FILE`) prove no host gone, so the log of the host the next
/// daemon adopted is still read back, and its full access found.
#[tokio::test]
async fn an_adopted_host_in_full_access_ends_under_mdm_off_though_its_records_cannot_be_read() {
    let (mut daemon, _session, harness_pid) = left_in_bypass("mdmrecunread", None).await;
    let flag = daemon.home.join("records-fail");
    daemon.env.push(("ACPMUX_TEST_HOST_RECORDS_FAIL_FILE".into(), flag.to_string_lossy().into()));
    daemon.start();
    let mut rpc = daemon.rpc().await;
    rpc.call("_acpmux/status", json!({})).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(alive(harness_pid), "the next daemon ended the agent before the push");
    std::fs::write(&flag, "").unwrap();
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let ended = gone_within(harness_pid, Duration::from_secs(10));
    let _ = std::fs::remove_file(&flag);
    assert!(ended, "unreadable host records hid an adopted agent's full access from the push");
}

/// Review 27 of #23322: a subagent's mode is not its session's. A subagent that reported an
/// asking mode after the session's harness moved into full access does not hide that mode from
/// the next daemon, which ends the host under MDM's off.
#[tokio::test]
async fn a_subagents_mode_does_not_hide_its_sessions_full_access_across_a_restart() {
    let (mut daemon, _session, harness_pid) =
        left_in_bypass("mdmsub", Some("subagent-mode: default")).await;
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "a subagent's asking mode hid the session's bypassPermissions under the managed off"
    );
}

/// Review 51 of #23322: what a saved chat says of its modes can be older than what its harness last
/// reported (the daemon died before it saved them). A host a restart left that reported a
/// full-access mode, or a full-access value of its mode option, ends under MDM's off although the
/// saved chat says it asks: the next daemon reads what the host reported back from the log.
#[tokio::test]
async fn a_left_host_ends_under_mdm_off_by_the_modes_it_reported_not_the_saved_ones() {
    for (tag, env, moved) in [
        ("mdmstalemode", json!({"FAKE_FULL_ACCESS": "1"}), "set-mode: full-access"),
        ("mdmstaleopt", json!({"FAKE_MODE_OPTION": "1"}), "set-mode-option: full-access"),
    ] {
        let mut daemon = Daemon::new(tag, "ask");
        daemon.sigterm();
        let fake = json!({"argv": ["python3", FAKE], "env": env});
        let config = json!({"harnesses": {"fake": fake}, "defaultHarness": "fake",
                            "permissionPolicy": "ask"});
        std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
        daemon.start();
        let session = new_session(&daemon).await;
        let mut rpc = daemon.rpc().await;
        let prompt = json!({"sessionId": session, "prompt": [{"type": "text", "text": moved}]});
        rpc.call("session/prompt", prompt).await;
        let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
        daemon.sigterm();
        drop(rpc);
        assert!(alive(harness_pid), "{tag}: SIGTERM ended the agent");
        // The saved chat as a daemon that died before it saved the report would leave it: asking.
        let saved = daemon.saved_meta_path(&session);
        let mut meta: Value = serde_json::from_slice(&std::fs::read(&saved).unwrap()).unwrap();
        if let Some(modes) = meta.get_mut("modes").filter(|m| m["currentModeId"] == "full-access") {
            modes["currentModeId"] = json!("normal");
        }
        for o in meta.get_mut("configOptions").and_then(Value::as_array_mut).into_iter().flatten() {
            if o["currentValue"] == "full-access" {
                o["currentValue"] = json!("normal");
            }
        }
        std::fs::write(&saved, meta.to_string()).unwrap();

        record_mdm_off(&daemon);
        daemon.start();
        assert!(
            gone_within(harness_pid, Duration::from_secs(10)),
            "{tag}: the next daemon adopted a full-access agent on the modes its chat saved earlier"
        );
    }
}

/// Review 61 of #23322: under MDM's off, a host a restart left whose log cannot be read back
/// (the debug seam `ACPMUX_TEST_LEFT_HOST_SCAN_FAILS`) is not known to ask, so it is ended, never
/// adopted: its harness had moved itself into full access, which only the log says.
#[tokio::test]
async fn a_left_host_whose_log_cannot_be_read_ends_under_mdm_off() {
    let (mut daemon, _session, harness_pid) = left_in_bypass("mdmscanfail", None).await;
    daemon.env.push(("ACPMUX_TEST_LEFT_HOST_SCAN_FAILS".to_owned(), "1".to_owned()));
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the next daemon adopted a host whose log it could not read under the managed off"
    );
}

/// Review 2 of #26054: under MDM's off, a left host whose log read back finds no record (its
/// segments could not be listed this time; the debug seam `ACPMUX_TEST_LEFT_HOST_SCAN_EMPTY`)
/// is not known to ask: the read never saw the host's start, so it is ended, never adopted.
#[tokio::test]
async fn a_left_host_whose_log_reads_back_empty_ends_under_mdm_off() {
    let (mut daemon, _session, harness_pid) = left_in_bypass("mdmscanempty", None).await;
    daemon.env.push(("ACPMUX_TEST_LEFT_HOST_SCAN_EMPTY".to_owned(), "1".to_owned()));
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the next daemon adopted a host whose log read back nothing under the managed off"
    );
}

/// Rewrites the first record of `session`'s log whose line holds every one of `marks` with
/// `rewrite`, for the next daemon to read.
pub(super) fn rewrite_log_record(
    daemon: &Daemon,
    session: &str,
    marks: &[&str],
    rewrite: impl Fn(&str) -> String,
) {
    let dir = daemon.home.join("sessions").join(session).join("events");
    let mut files: Vec<PathBuf> =
        std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path()).collect();
    files.sort();
    for file in files {
        let text = std::fs::read_to_string(&file).unwrap();
        let Some(line) = text.lines().find(|l| marks.iter().all(|m| l.contains(m))) else {
            continue;
        };
        std::fs::write(&file, text.replacen(line, &rewrite(line), 1)).unwrap();
        return;
    }
    panic!("no record holds {marks:?}");
}

/// Review 62 of #23322: under MDM's off, a left host whose log lost a record since it started (a
/// torn or malformed line) is not known to ask: it ends, never adopted. The lost record is the one
/// where its harness moved itself into full access.
#[tokio::test]
async fn a_left_host_whose_log_lost_a_record_ends_under_mdm_off() {
    let (mut daemon, session, harness_pid) = left_in_bypass("mdmtorn", None).await;
    let marks = ["\"kind\":\"current_mode_update\"", "bypassPermissions"];
    rewrite_log_record(&daemon, &session, &marks, |line| line[..line.len() / 2].to_owned());
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the next daemon adopted a host whose log lost a record under the managed off"
    );
}

/// Review 62 of #23322: a mode a harness reports while a load replays its history is logged as
/// `current_mode_update.replay` and counts as live (`on_update`). Under MDM's off the next daemon
/// reads it back too.
#[tokio::test]
async fn a_full_access_mode_reported_during_a_load_ends_a_left_host_under_mdm_off() {
    let (mut daemon, session, harness_pid) = left_in_bypass("mdmloadmode", None).await;
    let marks = ["\"kind\":\"current_mode_update\"", "bypassPermissions"];
    rewrite_log_record(&daemon, &session, &marks, |line| {
        line.replacen(
            "\"kind\":\"current_mode_update\"",
            "\"kind\":\"current_mode_update.replay\"",
            1,
        )
    });
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "a full-access mode the harness reported during a load was not read back"
    );
}

/// Review 62 of #23322: a fork's answer describes the new chat, not this one. A chat whose harness
/// moved its mode option to full access and was then forked (the fork answers its harness's
/// defaults) still runs in full access: under MDM's off the next daemon ends that host though the
/// saved chat is older and says it asks.
#[tokio::test]
async fn a_forks_answer_does_not_hide_its_parents_full_access_under_mdm_off() {
    let mut daemon = Daemon::new("mdmforkans", "ask");
    daemon.sigterm();
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_NO_MODES": "1",
                      "FAKE_MODE_OPTION": "1", "FAKE_FORK_DEFAULTS": "1"}});
    let config =
        json!({"harnesses": {"fake": fake}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let moved = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-option: full-access"}]});
    rpc.call("session/prompt", moved).await;
    rpc.call("session/fork", json!({"sessionId": session, "cwd": daemon.home})).await;
    let harness_pid = daemon.host_record(&session)["harness_pid"].as_i64().unwrap();
    daemon.sigterm();
    drop(rpc);
    assert!(alive(harness_pid), "SIGTERM ended the agent");
    // The saved chat as a daemon that died before it saved the report would leave it: asking.
    let saved = daemon.saved_meta_path(&session);
    let mut meta: Value = serde_json::from_slice(&std::fs::read(&saved).unwrap()).unwrap();
    for o in meta.get_mut("configOptions").and_then(Value::as_array_mut).into_iter().flatten() {
        if o["currentValue"] == "full-access" {
            o["currentValue"] = json!("normal");
        }
    }
    std::fs::write(&saved, meta.to_string()).unwrap();
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the fork's answer hid its parent's full access from the next daemon"
    );
}

/// Review 63 of #23322: a torn last record (the daemon died while writing it) leaves no gap in
/// `seq`, yet the record is lost. Under MDM's off the next daemon does not adopt a host whose log
/// ends in one: the lost record is where its harness moved itself into full access.
#[tokio::test]
async fn a_left_host_whose_log_ends_in_a_torn_record_ends_under_mdm_off() {
    let (mut daemon, session, harness_pid) = left_in_bypass("mdmtail", None).await;
    // The journal's lines go to the files first, so the tear below is the log's last word.
    let saved = daemon.saved_meta_path(&session);
    let dir = daemon.home.join("sessions").join(&session).join("events");
    let mut files: Vec<PathBuf> =
        std::fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path()).collect();
    files.sort();
    let file = files
        .iter()
        .find(|f| std::fs::read_to_string(f).unwrap().contains("\"kind\":\"current_mode_update\""));
    let file = file.expect("the mode report is in the log");
    let text = std::fs::read_to_string(file).unwrap();
    let at = text.find("\"kind\":\"current_mode_update\"").unwrap();
    let line_start = text[..at].rfind('\n').map_or(0, |n| n + 1);
    let seq: u64 = text[line_start..]
        .strip_prefix("{\"seq\":")
        .unwrap()
        .split(',')
        .next()
        .unwrap()
        .parse()
        .unwrap();
    // The log ends halfway through that record: everything after it was never written, and the
    // daemon died before it saved the chat, so the next daemon numbers its records from there.
    std::fs::write(file, &text[..at]).unwrap();
    for later in files.iter().filter(|f| *f > file) {
        std::fs::remove_file(later).unwrap();
    }
    let mut meta: Value = serde_json::from_slice(&std::fs::read(&saved).unwrap()).unwrap();
    meta["lastSeq"] = json!(seq - 1);
    std::fs::write(&saved, meta.to_string()).unwrap();
    record_mdm_off(&daemon);
    daemon.start();
    assert!(
        gone_within(harness_pid, Duration::from_secs(10)),
        "the next daemon adopted a host whose log ends in a torn record under the managed off"
    );
}

/// Review 69 of #23322: under MDM's off, a full-access mode the harness reported counts as soon as
/// it is logged, before the inbound loop applies it (the debug seam `ACPMUX_TEST_UPDATE_DELAY_MS`
/// holds it there): the next prompt never reaches that agent, through `child_for`'s fast path or
/// any other.
#[tokio::test]
async fn a_full_access_report_counts_before_it_is_applied_under_mdm_off() {
    let delay = [("ACPMUX_TEST_UPDATE_DELAY_MS", "1500")];
    let mut daemon = Daemon::with_env("mdmunapplied", "ask", &delay);
    daemon.sigterm();
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let config =
        json!({"harnesses": {"fake": fake}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    // The turn ends; the harness reports full access 300 ms later, outside any turn, and the
    // inbound loop applies that report 1.5 s after it is logged.
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 300 full-access"}]});
    rpc.call("session/prompt", later).await;
    tokio::time::sleep(Duration::from_millis(800)).await;
    let next = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    rpc.reply("session/prompt", next).await;
    // From the agent's full-access report to the next `host_started`, no prompt was written.
    let mut reported = false;
    for e in daemon.events(&session) {
        match (e["dir"].as_str(), e["kind"].as_str()) {
            (Some("in"), Some("current_mode_update")) => {
                reported = e["msg"]["params"]["update"]["currentModeId"] == "full-access";
            }
            (Some("mux"), Some("host_started")) => reported = false,
            (Some("out"), Some("session/prompt")) => {
                assert!(!reported, "a prompt reached the agent after it reported full access: {e}")
            }
            _ => {}
        }
    }
}

/// Review 3 of #26052: an agent MDM's off ended before the inbound loop applied its full-access
/// report (`ACPMUX_TEST_UPDATE_DELAY_MS` holds it there) leaves that report to no one: applied
/// after the next agent started, it would end that agent too. The next agent runs on.
#[tokio::test]
async fn a_report_of_an_agent_mdm_ended_leaves_the_next_agent_alone() {
    let delay = [("ACPMUX_TEST_UPDATE_DELAY_MS", "2000")];
    let mut daemon = Daemon::with_env("mdmlatereport", "ask", &delay);
    daemon.sigterm();
    let fake = json!({"argv": ["python3", FAKE], "env": {"FAKE_FULL_ACCESS": "1"}});
    let config =
        json!({"harnesses": {"fake": fake}, "defaultHarness": "fake", "permissionPolicy": "ask"});
    std::fs::write(daemon.home.join("config.json"), config.to_string()).unwrap();
    daemon.start();
    let session = new_session(&daemon).await;
    let mut rpc = daemon.rpc().await;
    let pushed = rpc.call("_acpmux/chat_settings", mdm_off_push()).await;
    assert_eq!(pushed["applied"], true, "{pushed}");
    let later = json!({"sessionId": session,
                       "prompt": [{"type": "text", "text": "set-mode-after: 100 full-access"}]});
    rpc.call("session/prompt", later).await;
    // The report is in the log before the inbound loop holds it (`ACPMUX_TEST_UPDATE_DELAY_MS`).
    daemon.wait_event(&session, "the full-access report", |e| {
        e["dir"] == "in"
            && e["kind"] == "current_mode_update"
            && e["msg"]["params"]["update"]["currentModeId"] == "full-access"
    });
    // The agent that reported, from the log: its host record is gone once the held report ends
    // it, 2 s after the report reached the inbound loop, which a loaded host passes before a
    // read of the record (the full-run failure "host record: NotFound").
    let events = daemon.events(&session);
    let started = events.iter().rev().find(|e| e["kind"] == "host_started");
    let first_pid = started.and_then(|e| e["msg"]["hostPid"].as_i64()).expect("host_started");
    // The next prompt ends the agent that reported full access and starts another.
    let next = json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]});
    let answered = rpc.reply("session/prompt", next.clone()).await;
    assert!(gone_within(first_pid, Duration::from_secs(10)), "the reporting agent ran on");
    // The next agent runs a prompt (this one, or the one after if this one was refused).
    if answered["result"]["stopReason"] != "end_turn" {
        let again = rpc.reply("session/prompt", next).await;
        assert_eq!(again["result"]["stopReason"], "end_turn", "{answered} {again}");
    }
    // No record: the next agent already ended.
    let record = std::fs::read(daemon.home.join("hosts").join(format!("{session}.json")));
    let record: Value = serde_json::from_slice(&record.unwrap_or_default()).unwrap_or_default();
    let next_pid = record["host_pid"].as_i64();
    assert!(next_pid.is_some(), "the ended agent's late report ended the agent after it");
    let next_pid = next_pid.unwrap();
    assert_ne!(next_pid, first_pid);
    // Past the held report.
    tokio::time::sleep(Duration::from_millis(3000)).await;
    assert!(alive(next_pid), "the ended agent's late report ended the agent after it");
}
