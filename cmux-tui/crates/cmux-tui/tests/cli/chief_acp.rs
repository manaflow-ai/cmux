//! `cmux chief acp`: the Chief as an ACP agent on stdin and stdout, so the
//! agent chat's harness picker can start a chat backed by the Chief (user,
//! 2026-10-30: "add our chief chat harness to one of the options in the acp
//! chat UI"). Run against a real headless daemon with a stand-in brain, as
//! `cmux chief -p` is: a prompt is a `user_local` message in the Chief
//! conversation Home shows, and the Chief's reply streams back as
//! `agent_message_chunk` updates until its turn ends.

use super::*;
use serde_json::{Value, json};

/// `cmux --socket S chief acp` with pipes on stdin and stdout.
struct Agent {
    child: Child,
    stdin: std::process::ChildStdin,
    lines: mpsc::Receiver<Value>,
    next: u64,
}

impl Agent {
    fn start(server: &HeadlessServer) -> Self {
        Self::start_with(server, &[])
    }

    fn start_with(server: &HeadlessServer, flags: &[&str]) -> Self {
        let mut command = Command::new(bin());
        command
            .arg("--socket")
            .arg(&server.socket)
            .args(["chief", "acp"])
            .args(flags)
            .env("LC_ALL", "C")
            .env_remove("CMUX_TUI_SOCKET");
        for key in
            ["ACPMUX_ENV", "ACPMUX_SESSION_ID", "ACPMUX_SESSION_NAME", "CMUX_AGENT_PRINCIPAL"]
        {
            command.env_remove(key);
        }
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        let stdin = child.stdin.take().unwrap();
        let stdout = child.stdout.take().unwrap();
        let (tx, lines) = mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                let Ok(line) = line else { break };
                let value: Value = serde_json::from_str(&line)
                    .unwrap_or_else(|e| panic!("stdout is not JSON-RPC ({e}): {line}"));
                if tx.send(value).is_err() {
                    break;
                }
            }
        });
        Self { child, stdin, lines, next: 1 }
    }

    fn send(&mut self, method: &str, params: Value) -> u64 {
        let id = self.next;
        self.next += 1;
        let body = json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params});
        writeln!(self.stdin, "{body}").unwrap();
        id
    }

    /// The answer to request `id`, and the notifications before it.
    fn answer(&mut self, id: u64) -> (Value, Vec<Value>) {
        let mut notes = Vec::new();
        loop {
            let line = self.lines.recv_timeout(Duration::from_secs(30)).expect("no answer");
            if line["id"] == id && line.get("method").is_none() {
                return (line, notes);
            }
            notes.push(line);
        }
    }

    fn call(&mut self, method: &str, params: Value) -> (Value, Vec<Value>) {
        let id = self.send(method, params);
        self.answer(id)
    }
}

impl Drop for Agent {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// The text the `agent_message_chunk` updates of `notes` stream, in order.
fn streamed(notes: &[Value], session: &str) -> String {
    notes
        .iter()
        .filter(|n| n["method"] == "session/update" && n["params"]["sessionId"] == session)
        .filter(|n| n["params"]["update"]["sessionUpdate"] == "agent_message_chunk")
        .filter_map(|n| n["params"]["update"]["content"]["text"].as_str())
        .collect()
}

#[test]
fn chief_acp_sends_a_prompt_as_the_person_and_streams_the_reply_until_the_turn_ends() {
    let server = HeadlessServer::start("chief-acp");
    let mut home = Conn::open(&server.socket);
    let conversation = chief_conversation(&mut home);
    let token =
        home.request("conversation-agent-token", json!({"participant": "agent_mux"}))["token"]
            .as_str()
            .unwrap()
            .to_owned();
    home.request("subscribe", json!({}));
    let mut agent = Agent::start(&server);

    let (init, _) = agent.call(
        "initialize",
        json!({"protocolVersion": 1, "clientCapabilities": {"fs": {"readTextFile": false}}}),
    );
    assert_eq!(init["result"]["protocolVersion"], 1, "{init}");
    assert_eq!(init["result"]["agentCapabilities"]["loadSession"], true, "{init}");
    assert_eq!(init["result"]["agentInfo"]["title"], "Chief", "{init}");
    // The relay runs no tool, so it asks before every one: without this claim acpmux refuses
    // every prompt to a Chief inbox made under policy `ask` (acp-chief-issues 2026-11-27).
    assert_eq!(
        init["result"]["agentCapabilities"]["_meta"]["acpmux"]["asksBeforeTools"], true,
        "{init}"
    );

    let (created, _) = agent.call("session/new", json!({"cwd": "/tmp", "mcpServers": []}));
    let session = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
    let session = session.to_owned();

    let brain = fake_brain(server.socket.clone(), conversation, token, false);
    let (reply, notes) = agent.call(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "status?"}]}),
    );
    brain.join().unwrap();
    assert_eq!(reply["result"]["stopReason"], "end_turn", "{reply}");
    assert_eq!(streamed(&notes, &session), "echo: status?", "{notes:?}");

    // Home shows the prompt as the person's message, then the Chief's reply.
    let mut seen = Vec::new();
    while seen.len() < 2 {
        let event = home.event();
        if event["event"] == "conversation-changed" && event["change"]["kind"] == "message" {
            seen.push(event["change"]["message"].clone());
        }
    }
    assert_eq!(seen[0]["author"], "user_local");
    assert_eq!(text_of(&seen[0]), "status?");
    assert_eq!(seen[1]["author"], "agent_mux");

    // A session acpmux saved earlier loads again: every session is the one Chief chat.
    let (loaded, _) = agent.call(
        "session/load",
        json!({"sessionId": "chief-earlier", "cwd": "/tmp", "mcpServers": []}),
    );
    assert!(loaded.get("error").is_none(), "{loaded}");
}

#[test]
fn chief_acp_refuses_an_empty_prompt_and_a_cancel_ends_the_wait() {
    let server = HeadlessServer::start("chief-acp-cancel");
    let mut home = Conn::open(&server.socket);
    let _conversation = chief_conversation(&mut home);
    home.request("subscribe", json!({}));
    let mut agent = Agent::start(&server);
    agent.call("initialize", json!({"protocolVersion": 1}));
    let (created, _) = agent.call("session/new", json!({"cwd": "/tmp", "mcpServers": []}));
    let session = created["result"]["sessionId"].as_str().unwrap().to_owned();

    let (empty, _) = agent.call(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "  "}]}),
    );
    assert!(empty.get("error").is_some(), "an empty prompt is refused: {empty}");

    // No brain answers: the prompt waits until the client cancels it.
    let id = agent.send(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "anyone?"}]}),
    );
    assert_eq!(text_of(&home.person_message()), "anyone?");
    writeln!(
        agent.stdin,
        "{}",
        json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": session}})
    )
    .unwrap();
    let (cancelled, _) = agent.answer(id);
    assert_eq!(cancelled["result"]["stopReason"], "cancelled", "{cancelled}");
}

#[test]
fn chief_acp_keeps_sender_and_thread_per_prompt_across_cancels() {
    let server = HeadlessServer::start("chief-acp-origin");
    let mut home = Conn::open(&server.socket);
    let _conversation = chief_conversation(&mut home);
    home.request("subscribe", json!({}));
    let mut agent = Agent::start(&server);
    agent.call("initialize", json!({"protocolVersion": 1}));
    let (created, _) = agent.call("session/new", json!({"cwd": "/tmp", "mcpServers": []}));
    let session = created["result"]["sessionId"].as_str().unwrap().to_owned();
    let legacy = "[inbox] New messages from other agents in 1 thread.\n- 1 new in Notes from Basil: done (thread topic:notes)";
    for (text, sender, key, label) in [
        (
            "report",
            json!({"name":"Basil","class":"question","threadId":"pr:7","verified":true}),
            "agent~unverified~question~pr:7~",
            "[from Basil (",
        ),
        (
            "reply",
            json!({"name":"Basil","sessionName":"Basil","sessionId":"s","class":"result","threadId":"pr:8","verified":true}),
            "agent~Basil~result~pr:8~",
            "[from Basil] reply",
        ),
        (legacy, Value::Null, "agent~acpmux~result~~", "[from acpmux] "),
        ("[inbox] my own words", Value::Null, "cli-", "[inbox] my own words"),
    ] {
        let mut params = json!({"sessionId": session, "prompt":[{"type":"text","text":text}]});
        if !sender.is_null() {
            params["_meta"] = json!({"acpmux":{"sender":sender}});
        }
        let id = agent.send("session/prompt", params);
        let row = home.person_message();
        assert!(row["client_msg_id"].as_str().is_some_and(|v| v.starts_with(key)), "{row}");
        assert!(text_of(&row).starts_with(label), "{row}");
        writeln!(
            agent.stdin,
            "{}",
            json!({"jsonrpc": "2.0", "method": "session/cancel", "params": {"sessionId": session}})
        )
        .unwrap();
        let (cancelled, _) = agent.answer(id);
        assert_eq!(cancelled["result"]["stopReason"], "cancelled", "{cancelled}");
    }
}

#[test]
fn chief_acp_answers_a_model_probe_without_opening_the_chief() {
    // acpmux probes every ACP harness at its start (spawn, initialize, session/new, kill):
    // that must never start or wake a Chief, so session/new opens nothing, even where no
    // Chief conversation exists yet. The first prompt says so instead.
    let server = HeadlessServer::start("chief-acp-probe");
    let mut agent = Agent::start(&server);
    agent.call("initialize", json!({"protocolVersion": 1}));
    let (created, _) = agent.call("session/new", json!({"cwd": "/tmp", "mcpServers": []}));
    let session = created["result"]["sessionId"].as_str().unwrap_or_else(|| panic!("{created}"));
    let session = session.to_owned();
    let mut home = Conn::open(&server.socket);
    let listed = home.request("conversation-list", json!({}));
    assert_eq!(listed["conversations"], json!([]), "the probe made a conversation: {listed}");
    let (refused, _) = agent.call(
        "session/prompt",
        json!({"sessionId": session, "prompt": [{"type": "text", "text": "hi"}]}),
    );
    let message = refused["error"]["message"].as_str().unwrap_or_default();
    assert!(message.contains("no Chief conversation"), "{refused}");
}

/// A relay notification is read in Home. Returning ambient draft text or
/// a combined answer to the sending agent leaks the person's other work.
fn relay_response(name: &str, sender: Value, parts: Value, shared: bool) -> String {
    let (server, _home, conversation, token) = chief_daemon(name);
    let mut brain = bound_brain(&server.socket, &token);
    let mut agent = Agent::start(&server);
    agent.call("initialize", json!({"protocolVersion":1}));
    let (created, _) = agent.call("session/new", json!({"cwd":"/tmp", "mcpServers":[]}));
    let session = created["result"]["sessionId"].as_str().unwrap().to_owned();
    let request = agent.send(
        "session/prompt",
        json!({
            "sessionId":session, "_meta":{"acpmux":{"sender":sender}},
            "prompt":[{"type":"text","text":"status update"}]
        }),
    );
    let message = brain.person_message();
    let id = message["id"].as_str().unwrap();
    assert!(message["client_msg_id"].as_str().unwrap().starts_with("agent~"));
    let mut answers = vec![id];
    if shared {
        answers.push("msg_person");
    }
    if name == "relay-notice" {
        answers.clear();
    }
    if name != "relay-delayed-cursor" {
        let seq = message["seq"].as_u64().unwrap();
        brain.request(
            "conversation-op",
            json!({"conversation":conversation, "idempotency_key":format!("cursor:{seq}"),
                "op":{"kind":"read_cursor.set","seq":seq}}),
        );
    }
    typing(&mut brain, &conversation, true);
    if name == "relay-late" {
        // The tool post reaches Home first. The final reply can wait
        // for the conversation's pacing window past typing-off.
        reply(&mut brain, &conversation, "turn:optchat:8", text_parts("home only"), &[], &[]);
        typing(&mut brain, &conversation, false);
    }
    if name == "relay-foreign" {
        reply(&mut brain, &conversation, "turn:optchat:8", text_parts("private note"), &[], &[]);
        reply(
            &mut brain,
            &conversation,
            "turn:optchat:9",
            text_parts("private answer"),
            &["msg_person"],
            &[],
        );
        typing(&mut brain, &conversation, false);
        typing(&mut brain, &conversation, true);
    }
    reply(&mut brain, &conversation, "turn:optchat:10", parts, &answers, &[]);
    typing(&mut brain, &conversation, false);
    let (result, notes) = agent.answer(request);
    assert_eq!(result["result"]["stopReason"], "end_turn", "{result}");
    streamed(&notes, &session)
}

fn verified(class: &str) -> Value {
    json!({"name":"Basil","sessionName":"Basil","sessionId":"session-1","verified":true,"class":class})
}

#[test]
fn chief_acp_silent_marker_completes_without_a_chat_chunk() {
    let parts = json!([{"type":"work", "session":"optchat-turn-4", "status":"done"}]);
    assert_eq!(relay_response("relay-marker", verified("question"), parts, false), "");
}

#[test]
fn chief_acp_unverified_caller_does_not_receive_home_text() {
    let sender = json!({"name":"Basil","class":"question","verified":true});
    assert_eq!(relay_response("relay-anon", sender, text_parts("owner marker"), false), "");
}

#[test]
fn chief_acp_one_way_reports_do_not_echo_private_results() {
    for class in ["result", "fyi", "action"] {
        assert_eq!(
            relay_response("relay-report", verified(class), text_parts("owner marker"), false),
            ""
        );
    }
}

#[test]
fn chief_acp_receipt_completes_after_an_unscoped_home_post_without_echoing_it() {
    assert_eq!(relay_response("relay-notice", verified("fyi"), text_parts("home only"), false), "");
}

#[test]
fn chief_acp_verified_questions_receive_only_their_own_answer() {
    assert_eq!(
        relay_response("relay-match", verified("question"), text_parts("for Basil"), false),
        "for Basil"
    );
    assert_eq!(
        relay_response("relay-shared", verified("question"), text_parts("also for owner"), true),
        ""
    );
}

#[test]
fn chief_acp_question_waits_past_unscoped_and_unrelated_turns() {
    assert_eq!(
        relay_response("relay-foreign", verified("question"), text_parts("for Basil"), false),
        "for Basil"
    );
}

#[test]
fn chief_acp_question_waits_for_the_paced_answer_after_a_tool_post() {
    assert_eq!(
        relay_response("relay-late", verified("block"), text_parts("for Basil"), false),
        "for Basil"
    );
}

#[test]
fn chief_acp_exact_answer_precedes_a_delayed_cursor() {
    assert_eq!(
        relay_response(
            "relay-delayed-cursor",
            verified("question"),
            text_parts("for Basil"),
            false
        ),
        "for Basil"
    );
}

#[test]
fn chief_acp_acknowledges_a_saved_fyi_before_the_brain_finishes() {
    let server = HeadlessServer::start("chief-acp-saved-fyi");
    let mut home = Conn::open(&server.socket);
    let _conversation = chief_conversation(&mut home);
    home.request("subscribe", json!({}));
    let mut agent = Agent::start(&server);
    agent.call("initialize", json!({"protocolVersion":1}));
    let (created, _) = agent.call("session/new", json!({"cwd":"/tmp","mcpServers":[]}));
    let session = created["result"]["sessionId"].as_str().unwrap().to_owned();
    for sender in [verified("fyi"), json!({"name":"AppleTester","class":"fyi"})] {
        let id=agent.send("session/prompt",json!({"sessionId":session,"_meta":{"acpmux":{"sender":sender}},
            "prompt":[{"type":"text","text":"[inbox] New messages from other agents in 1 thread.\n- Sample."}]}));
        let row = home.person_message();
        assert!(
            row["client_msg_id"]
                .as_str()
                .is_some_and(|v| v.starts_with("agent~") && v.contains("~fyi~"))
        );
        // No fake reply or read cursor. The owner has the message, but
        // the model is still occupied by an independent task.
        let ack =
            agent.lines.recv_timeout(Duration::from_secs(3)).expect("FYI waited for a model turn");
        assert_eq!(ack["id"], id);
        assert_eq!(ack["result"]["stopReason"], "end_turn");
        assert_eq!(ack["result"]["_meta"]["acpmux"]["delivery"], "posted");
    }
    let id = agent.send(
        "session/prompt",
        json!({"sessionId":session,"prompt":[{"type":"text","text":"My own next turn."}]}),
    );
    let row = home.person_message();
    assert!(row["client_msg_id"].as_str().is_some_and(|v| v.starts_with("cli-person-")));
    writeln!(
        agent.stdin,
        "{}",
        json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":session}})
    )
    .unwrap();
    let (cancelled, _) = agent.answer(id);
    assert_eq!(cancelled["result"]["stopReason"], "cancelled");
}

#[test]
fn chief_acp_an_explicit_wait_on_an_fyi_still_waits_for_its_own_work() {
    let (server, _home, conversation, token) = chief_daemon("chief-acp-wait-fyi");
    let mut brain = bound_brain(&server.socket, &token);
    let mut agent = Agent::start_with(&server, &["--wait-agents"]);
    agent.call("initialize", json!({"protocolVersion":1}));
    let (created, _) = agent.call("session/new", json!({"cwd":"/tmp","mcpServers":[]}));
    let session = created["result"]["sessionId"].as_str().unwrap().to_owned();
    let id = agent.send(
        "session/prompt",
        json!({"sessionId":session,"_meta":{"acpmux":{"sender":verified("fyi")}},
        "prompt":[{"type":"text","text":"For your information."}]}),
    );
    let row = brain.person_message();
    let seq = row["seq"].as_u64().unwrap();
    brain.request("conversation-op",json!({"conversation":conversation,"idempotency_key":format!("cursor:{seq}"),"op":{"kind":"read_cursor.set","seq":seq}}));
    typing(&mut brain, &conversation, true);
    reply(
        &mut brain,
        &conversation,
        "turn:optchat:8",
        text_parts("separate owner update"),
        &[],
        &[],
    );
    typing(&mut brain, &conversation, false);
    // An unscoped post must not finish the explicit wait. Give the
    // daemon time to deliver typing-off before requesting cancellation.
    let mut before = Vec::new();
    while let Ok(frame) = agent.lines.recv_timeout(Duration::from_millis(550)) {
        assert_ne!(frame.get("id"), Some(&json!(id)), "unscoped post completed wait: {frame}");
        before.push(frame);
    }
    assert_eq!(streamed(&before, &session), "");
    // No receipt has arrived yet. The explicit wait remains cancellable.
    writeln!(
        agent.stdin,
        "{}",
        json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":session}})
    )
    .unwrap();
    let (cancelled, notes) = agent.answer(id);
    assert_eq!(cancelled["result"]["stopReason"], "cancelled");
    assert_eq!(streamed(&notes, &session), "");
}

fn shared_batch(agent: bool, script: bool, visible: bool) {
    let (server, _home, conversation, token) = chief_daemon("cli-overflow");
    let mut brain = bound_brain(&server.socket, &token);
    let mut args = if script { vec!["send", "status?", "--wait"] } else { vec!["-p", "status?"] };
    if agent {
        args.extend([if script { "--as" } else { "--from" }, "Basil", "--class", "question"]);
    }
    args.extend(["--json", "--timeout", "12"]);
    let output = std::thread::scope(|s| {
        let pending = s.spawn(|| chief_cli(&server, &args, ""));
        let row = brain.person_message();
        assert_eq!(row["client_msg_id"].as_str().unwrap().starts_with("agent~"), agent);
        let seq = row["seq"].as_u64().unwrap();
        brain.request("conversation-op",json!({"conversation":conversation,"idempotency_key":format!("cursor:{seq}"),"op":{"kind":"read_cursor.set","seq":seq}}));
        typing(&mut brain, &conversation, true);
        if agent {
            reply(
                &mut brain,
                &conversation,
                "other:optchat:9",
                text_parts("private Home progress"),
                &[],
                &[],
            );
        }
        let ids: Vec<_> =
            (1..=cmux_conversation::MAX_ANSWERS).map(|i| format!("msg_other{i}")).collect();
        let mut others: Vec<_> = ids.iter().map(String::as_str).collect();
        if visible {
            others.pop();
            others.push(row["id"].as_str().unwrap());
        }
        reply(
            &mut brain,
            &conversation,
            "turn:optchat:10",
            text_parts("shared Home answer"),
            &others,
            &[],
        );
        if !visible {
            reply(
                &mut brain,
                &conversation,
                "chief-receipt-af080daa7944b896-0",
                json!([{"type":"work","session":"chief-receipt-af080daa7944b896","status":"done"}]),
                &[row["id"].as_str().unwrap()],
                &[],
            );
        }
        typing(&mut brain, &conversation, false);
        pending.join().unwrap()
    });
    assert_success(&output);
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(!stdout.contains("private Home progress"), "{stdout}");
    assert_eq!(stdout.contains("shared Home answer"), !agent, "{stdout}");
}

#[test]
fn chief_acp_overflow_pipe_prints_shared_text_only_for_the_person() {
    shared_batch(false, false, false);
    shared_batch(true, false, false);
}

#[test]
fn chief_acp_overflow_send_wait_prints_shared_text_only_for_the_person() {
    shared_batch(false, true, false);
    shared_batch(true, true, false);
}

#[test]
fn chief_acp_mixed_pipe_prints_shared_text_only_for_the_person() {
    shared_batch(false, false, true);
    shared_batch(true, false, true);
}

#[test]
fn chief_acp_mixed_send_wait_prints_shared_text_only_for_the_person() {
    shared_batch(false, true, true);
    shared_batch(true, true, true);
}

#[test]
fn chief_acp_cancel_after_a_saved_fyi_does_not_need_a_live_wake_sender() {
    let (server, mut home, _, _) = chief_daemon("cli-fyi-cancel");
    home.request("subscribe", json!({}));
    let mut agent = Agent::start_with(&server, &["--timeout", "3"]);
    agent.call("initialize", json!({"protocolVersion":1}));
    let (created, _) = agent.call("session/new", json!({"cwd":"/tmp","mcpServers":[]}));
    let sid = created["result"]["sessionId"].as_str().unwrap().to_owned();
    let (posted, _)=agent.call("session/prompt",json!({"sessionId":sid,"_meta":{"acpmux":{"sender":verified("fyi")}},"prompt":[{"type":"text","text":"notice"}]}));
    assert_eq!(posted["result"]["_meta"]["acpmux"]["delivery"], "posted");
    let _ = home.person_message();
    // Queue both lines in one write while the worker still needs a new connection.
    let id = agent.next;
    let prompt = json!({"jsonrpc":"2.0","method":"session/prompt","id":id,"params":{"sessionId":sid,"prompt":[{"type":"text","text":"new question"}]}});
    let stop = json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":sid}});
    agent.stdin.write_all(format!("{prompt}\n{stop}\n").as_bytes()).unwrap();
    let (result, _) = agent.answer(id);
    assert_eq!(result["result"]["stopReason"], "cancelled", "{result}");
    // A cancel ends the caller's wait. It does not silently retract the message.
    let _ = home.person_message();
}

fn named_agent_reply(script: bool) {
    let (server, _home, conversation, token) = chief_daemon("named-agent-reply");
    let mut brain = bound_brain(&server.socket, &token);
    let mut args = if script {
        vec!["send", "status?", "--wait", "--as"]
    } else {
        vec!["-p", "status?", "--from"]
    };
    args.extend(["Basil", "--class", "question", "--json", "--timeout", "12"]);
    let output = std::thread::scope(|s| {
        let pending = s.spawn(|| chief_cli(&server, &args, ""));
        let row = brain.person_message();
        let id = row["id"].as_str().unwrap();
        let seq = row["seq"].as_u64().unwrap();
        brain.request("conversation-op", json!({"conversation":conversation,"idempotency_key":format!("cursor:{seq}"),"op":{"kind":"read_cursor.set","seq":seq}}));
        typing(&mut brain, &conversation, true);
        // A plain send can inherit the same thread. Only an explicit
        // reply from Chief acknowledging this request is addressed to Basil.
        for (key, text, answers) in [
            (format!("send-{conversation}-1234567890abcdef"), "unrelated Home note", vec![]),
            (format!("reply-{conversation}-{id}-1234567890abcdef"), "Basil answer", vec![id]),
        ] {
            let params = json!({"conversation":conversation,"idempotency_key":key,
                "op":{"kind":"message.send","client_msg_id":key,"parts":text_parts(text),
                    "reply_to":{"message_id":id,"part_index":0},"thread_root":id,"answers":answers}});
            let deadline = Instant::now() + Duration::from_secs(8);
            while let Some(why) = brain.attempt("conversation-op", params.clone()) {
                assert!(why.contains("agent_rate") && Instant::now() < deadline, "{key}: {why}");
                std::thread::sleep(Duration::from_millis(200));
            }
        }
        typing(&mut brain, &conversation, false);
        pending.join().unwrap()
    });
    assert_success(&output);
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(!stdout.contains("unrelated Home note"), "{stdout}");
    assert!(stdout.contains("Basil answer"), "{stdout}");
}

#[test]
fn chief_acp_named_reply_scope_is_required_even_in_the_right_thread() {
    named_agent_reply(false);
    named_agent_reply(true);
}
