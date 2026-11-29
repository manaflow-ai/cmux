//! A Claude Code subagent that reaches acpmux through MCP tools (`mcp__acpmux__*`, or cmux's
//! `acpmux_*` and `cmux_exec` in front of them), not through Bash (W5-M follow-up, 2026-11-08).
//! The incident's subagent started `acpmux run` and `acpmux send --wait` with
//! `cmux.acpmux_bg_start` in a `cmux_exec` script: no Bash call, so no hook mark, and every
//! report went to its lead. Claude Code names each tool call by its tool use id, in the hook's
//! input (with the subagent's `agent_id`) and in the MCP request's
//! `_meta["claudecode/toolUseId"]`, so acpmux's PreToolUse hook records which subagent made the
//! call and acpmux's MCP server reads it there:
//!
//! - `send` names that subagent as its sender, so its no-wait report reaches the subagent, after
//!   its next tool call (the PostToolUse hook of that MCP call too), not the lead.
//! - `bg_start` runs its command as the subagent's Bash would (`ACPMUX_CALLER_SUBAGENT`), so the
//!   `acpmux run` / `send` it starts carries the subagent too.
//! - The lead's own call (no `agent_id`) and a call whose record its PostToolUse removed name
//!   no subagent.
use super::*;
use std::io::{BufRead, Write};

const SUB: &str = "a0a68e7af3df5967e";
const MARK: &str = "general-purpose:a0a68e7af3df5967e";
const WAIT: Duration = Duration::from_secs(20);

/// The hook's answer to `input` in session `session` (`acpmux __bg-hook HOME`).
fn hook(session: &str, input: Value) -> Option<Value> {
    let scratch = std::env::temp_dir().join(format!("w5m-mcp-hook-{}", std::process::id()));
    std::fs::create_dir_all(&scratch).unwrap();
    let mut child = daemon_env::acpmux(&scratch)
        .arg("__bg-hook")
        .arg(acpmux::config::home())
        .env("ACPMUX_SESSION_ID", session)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(input.to_string().as_bytes()).unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success(), "{out:?}");
    let text = String::from_utf8(out.stdout).unwrap();
    let text = text.trim();
    (!text.is_empty()).then(|| serde_json::from_str(text).unwrap())
}

/// The hook input of tool call `tool_use_id` of `tool`: the subagent's, or the lead's own when
/// `subagent` is false.
fn call_input(event: &str, tool: &str, tool_use_id: &str, subagent: bool) -> Value {
    let mut input = json!({"hook_event_name": event, "tool_name": tool,
        "tool_use_id": tool_use_id, "cwd": std::env::temp_dir(), "tool_input": {}});
    if subagent {
        input["agent_id"] = json!(SUB);
        input["agent_type"] = json!("general-purpose");
    }
    input
}

/// The in-process daemon on a socket of its own, as an agent's MCP server reaches it.
async fn socket(hub: &Arc<Hub>, name: &str) -> std::path::PathBuf {
    let path =
        std::env::temp_dir().join(format!("w5m-{name}-{}.sock", std::process::id() % 100_000));
    let _ = std::fs::remove_file(&path);
    let listener = acpmux::server::bind_unix(&path).await.unwrap();
    tokio::spawn(acpmux::server::serve_unix(hub.clone(), listener));
    path
}

/// One `tools/call` of `name` to a fresh `acpmux acpmux-mcp` of chat `session`, run as its
/// harness runs it (its caller token, this daemon's socket), with `meta` as Claude Code's
/// `_meta`; the call's result.
async fn mcp(sock: &Path, session: &str, name: &str, arguments: Value, meta: Value) -> Value {
    mcp_in(&acpmux::config::home(), sock, session, name, arguments, meta).await
}

/// [`mcp`] with `home` as the server's `ACPMUX_HOME` (its `config.json`, its subagent records).
async fn mcp_in(
    home: &Path,
    sock: &Path,
    session: &str,
    name: &str,
    arguments: Value,
    meta: Value,
) -> Value {
    let scratch = std::env::temp_dir().join(format!("w5m-mcp-{}", std::process::id()));
    std::fs::create_dir_all(&scratch).unwrap();
    let mut command = daemon_env::acpmux(&scratch);
    command
        .arg("acpmux-mcp")
        .env("ACPMUX_HOME", home)
        .env("ACPMUX_SEND_CLASS", "stale-inherited-class")
        .env("ACPMUX_SOCKET", sock)
        .env("ACPMUX_SESSION_ID", session)
        .env(acpmux::hub::person::CALLER_TOKEN_ENV, acpmux::hub::person::caller_token(session))
        .env(acpmux::hub::person::CALLER_SOCKET_ENV, sock)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped());
    let requests = [
        json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion":
            "2025-06-18", "capabilities": {}, "clientInfo": {"name": "claude-code", "version": "2"}}}),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
        json!({"jsonrpc": "2.0", "id": 2, "method": "tools/call",
               "params": {"name": name, "arguments": arguments, "_meta": meta}}),
    ];
    tokio::task::spawn_blocking(move || {
        let mut child = command.spawn().unwrap();
        let mut stdin = child.stdin.take().unwrap();
        for request in requests {
            writeln!(stdin, "{request}").unwrap();
        }
        let mut lines = std::io::BufReader::new(child.stdout.take().unwrap()).lines();
        let result = loop {
            let line = lines.next().expect("an MCP reply").unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v["id"] == 2 {
                break v["result"].clone();
            }
        };
        drop(stdin);
        let _ = child.kill();
        let _ = child.wait();
        result
    })
    .await
    .unwrap()
}

/// What a file a background task writes holds once it is there.
async fn written(path: &Path) -> String {
    tokio::time::timeout(WAIT, async {
        loop {
            if let Ok(text) = std::fs::read_to_string(path)
                && text.ends_with('\n')
            {
                return text;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the background task wrote its file")
}

#[tokio::test]
async fn lane_report_subagent_mcp_send_reports_to_the_subagent_that_called_it() {
    let hub = hub();
    let sock = socket(&hub, "send").await;
    let mut person = Client::new(&hub);
    let gate = super::subagents::fifo("mcp-send");
    let parent = super::subagents::parent_with_a_running_subagent(&hub, &mut person, &gate).await;
    let lane = Client::as_session(&hub, &parent).await.new_session("mcp-lane", json!({})).await;
    let tool = "mcp__cmux__cmux_exec";
    assert_eq!(hook(&parent, call_input("PreToolUse", tool, "toolu_01send", true)), None);
    let sent = mcp(
        &sock,
        &parent,
        "send",
        json!({"to": "mcp-lane", "text": "mcp finding"}),
        json!({"claudecode/toolUseId": "toolu_01send", "progressToken": 2}),
    )
    .await;
    assert_eq!(sent["isError"], false, "{sent}");
    super::subagents::turn_ended(&hub, &lane, 1).await;
    // The lane reads the subagent as its sender.
    let page = person.ok("_acpmux/events", json!({"sessionId": lane, "limit": 5000})).await;
    let prompts: String = page["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["dir"] == "out" && e["kind"] == "session/prompt")
        .map(|e| e["msg"]["params"]["prompt"].to_string())
        .collect();
    assert!(prompts.contains("parent's general-purpose subagent a0a68e7a"), "{prompts}");
    // Its report reaches the subagent as that MCP call ends, and the lead gets none.
    let deadline = Instant::now() + WAIT;
    let handed = loop {
        if let Some(out) = hook(&parent, call_input("PostToolUse", tool, "toolu_01send", true)) {
            break out;
        }
        assert!(Instant::now() < deadline, "no notice for the subagent");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let context = handed["hookSpecificOutput"]["additionalContext"].as_str().unwrap();
    assert!(context.contains("[mcp-lane]") && context.contains("echo: mcp finding"), "{context}");
    assert!(super::subagents::queued_reports(&mut person, &parent).await.is_empty());
    std::fs::write(&gate, "go").unwrap();
}

#[tokio::test]
async fn lane_report_subagent_mcp_bg_start_runs_as_the_subagent_that_called_it() {
    let hub = hub();
    hub.set_bg_runner(daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let sock = socket(&hub, "bg").await;
    let mut person = Client::new(&hub);
    let parent = person.new_session("parent", json!({})).await;
    let dir = std::env::temp_dir().join(format!("w5m-mcp-bg-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let start = |file: &str| {
        json!({"command": format!("printenv ACPMUX_CALLER_SUBAGENT > {file}; echo >> {file}"),
               "cwd": dir, "notify": false})
    };
    let meta = |id: &str| json!({"claudecode/toolUseId": id});
    let tool = "mcp__acpmux__bg_start";
    assert_eq!(hook(&parent, call_input("PreToolUse", tool, "toolu_01bg", true)), None);
    let r = mcp(&sock, &parent, "bg_start", start("sub.txt"), meta("toolu_01bg")).await;
    assert_eq!(r["isError"], false, "{r}");
    assert_eq!(written(&dir.join("sub.txt")).await.trim(), MARK);
    // The lead's own call names none.
    assert_eq!(hook(&parent, call_input("PreToolUse", tool, "toolu_01lead", false)), None);
    let r = mcp(&sock, &parent, "bg_start", start("lead.txt"), meta("toolu_01lead")).await;
    assert_eq!(r["isError"], false, "{r}");
    assert_eq!(written(&dir.join("lead.txt")).await.trim(), "");
    // Once the subagent's call ended, its id names nobody: no later call takes the subagent's name.
    hook(&parent, call_input("PostToolUse", tool, "toolu_01bg", true));
    let r = mcp(&sock, &parent, "bg_start", start("after.txt"), meta("toolu_01bg")).await;
    assert_eq!(r["isError"], false, "{r}");
    assert_eq!(written(&dir.join("after.txt")).await.trim(), "");
}

/// `run_wait` given a background task and a bound (`{"id": "bg-...", "timeoutSeconds": 900}`,
/// the call an agent made 2026-11-21 that came back at once with the task "running") blocks
/// until the task ends; with a bound shorter than the task it says plainly that it timed out.
#[tokio::test]
async fn run_wait_given_a_bg_task_and_a_timeout_waits_for_it_to_end() {
    let hub = hub();
    hub.set_bg_runner(daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let sock = socket(&hub, "run-wait").await;
    let mut person = Client::new(&hub);
    let parent = person.new_session("run-wait", json!({})).await;
    let start = |command: &str| json!({"command": command, "notify": false});
    let task = mcp(&sock, &parent, "bg_start", start("sleep 1; echo slept"), json!({})).await;
    let id = task["structuredContent"]["id"].as_str().unwrap().to_owned();
    let asked = Instant::now();
    let r =
        mcp(&sock, &parent, "run_wait", json!({"id": id, "timeoutSeconds": 900}), json!({})).await;
    let took = asked.elapsed();
    let s = &r["structuredContent"];
    assert_eq!((s["state"].as_str(), s["exitCode"].as_i64()), (Some("exited"), Some(0)), "{r}");
    assert!(s["text"].as_str().unwrap().contains("slept"), "{r}");
    assert_eq!(
        (s["wait"]["timedOut"].as_bool(), s["wait"]["clamped"].as_bool()),
        (Some(false), Some(false)),
        "{r}"
    );
    assert!(took < Duration::from_secs(60), "waited {took:?} for a 1 s task");
    // A bound shorter than the task: it waits the bound, then says it timed out, still running.
    let task = mcp(&sock, &parent, "bg_start", start("sleep 30"), json!({})).await;
    let id = task["structuredContent"]["id"].as_str().unwrap().to_owned();
    let asked = Instant::now();
    let r = mcp(&sock, &parent, "run_wait", json!({"id": id, "timeout": 1}), json!({})).await;
    assert!(asked.elapsed() >= Duration::from_secs(1), "{r}");
    assert!(text_of(&r).contains("timed out after waiting 1 s and it is still running"), "{r}");
    assert_eq!(r["structuredContent"]["wait"]["timedOut"], true, "{r}");
    let stop = mcp(&sock, &parent, "bg_stop", json!({"id": id}), json!({})).await;
    assert_eq!(stop["isError"], false, "{stop}");
}

fn text_of(result: &Value) -> String {
    result["content"][0]["text"].as_str().unwrap_or_default().to_owned()
}

/// The texts of the background task end messages session `parent` got, queued, run or held in
/// its inbox (`hub/bg_notify.rs`: provenance with `bgTaskId`; an orphan's exit-0 end goes through
/// the inbox, `holds_end`, and wakes the lead within seconds), once per task.
async fn bg_ends(person: &mut Client, parent: &str) -> Vec<String> {
    let page = person.ok("_acpmux/events", json!({"sessionId": parent, "limit": 5000})).await;
    let mut seen = std::collections::BTreeMap::new();
    for e in page["events"].as_array().unwrap() {
        let msg = &e["msg"];
        let task = &msg["_meta"]["provenance"]["bgTaskId"];
        let kind = e["kind"].as_str().unwrap_or_default();
        if !matches!(kind, "queued" | "user_message" | "inbox") || !task.is_string() {
            continue;
        }
        let queued = &msg["_meta"]["_acpmuxMessage"]["message"]["text"];
        let text = queued.as_str().or(msg["text"].as_str()).unwrap_or_default().to_owned();
        seen.entry(task.to_string()).or_insert(text);
    }
    seen.into_values().collect()
}

/// A command that prints `bg-finding-N` once `go` exists: it ends only after the start call's own
/// `PostToolUse`, so that hook never takes its end.
fn gated(go: &Path, n: u8) -> String {
    format!("while [ ! -e '{}' ]; do sleep 0.05; done; printf 'bg-%s\\n' finding-{n}", go.display())
}

/// The subagent starts `command` as a background task through acpmux's MCP `bg_start` (its end
/// message on, the default), as call `call`, then lets it end ([`gated`]). The start's answer
/// says when the subagent gets the end.
async fn subagent_bg_start(sock: &Path, parent: &str, call: &str, n: u8) {
    let go = std::env::temp_dir().join(format!("w5m-bg-go-{call}-{}", std::process::id()));
    let _ = std::fs::remove_file(&go);
    let tool = "mcp__acpmux__bg_start";
    assert_eq!(hook(parent, call_input("PreToolUse", tool, call, true)), None);
    let start = json!({"command": gated(&go, n), "description": "subagent check"});
    let r = mcp(sock, parent, "bg_start", start, json!({"claudecode/toolUseId": call})).await;
    assert_eq!(r["isError"], false, "{r}");
    let text = r["content"][0]["text"].as_str().unwrap_or_default();
    assert!(text.contains("after your next Bash or acpmux tool call"), "{text}");
    // Claude Code shows a subagent the structured result when there is one.
    let shown = r["structuredContent"]["endMessage"].as_str().unwrap_or_default();
    assert!(shown.contains("after your next Bash or acpmux tool call"), "{r}");
    assert_eq!(hook(parent, call_input("PostToolUse", tool, call, true)), None);
    std::fs::write(&go, "").unwrap();
}

/// A background task a subagent started (MCP `bg_start`) brings its end to that subagent while it
/// runs, after its next Bash or acpmux MCP call, as a lane's no-wait report does, and not to its
/// lead's chat (W5-M, lead decision 2026-11-08: the end message of the incident subagent's
/// `acpmux run` task carried the lane's reply into the lead's chat).
#[tokio::test]
async fn lane_report_subagent_mcp_a_bg_task_end_goes_to_the_subagent_that_started_it() {
    let hub = hub();
    hub.set_bg_runner(daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let sock = socket(&hub, "bgend").await;
    let mut person = Client::new(&hub);
    let gate = super::subagents::fifo("mcp-bgend");
    let parent = super::subagents::parent_with_a_running_subagent(&hub, &mut person, &gate).await;
    subagent_bg_start(&sock, &parent, "toolu_01bgend", 1).await;
    let deadline = Instant::now() + WAIT;
    let handed = loop {
        if let Some(out) = hook(&parent, call_input("PostToolUse", "Bash", "toolu_01b", true)) {
            break out;
        }
        assert!(Instant::now() < deadline, "no task end for the subagent");
        tokio::time::sleep(Duration::from_millis(100)).await;
    };
    let context = handed["hookSpecificOutput"]["additionalContext"].as_str().unwrap();
    assert!(context.contains("bg-finding-1"), "{context}");
    assert_eq!(bg_ends(&mut person, &parent).await, Vec::<String>::new(), "the lead got it");
    // Taken once: the lead does not get it when the subagent ends (its turn's end sweeps).
    std::fs::write(&gate, "go").unwrap();
    super::subagents::turn_ended(&hub, &parent, 1).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(bg_ends(&mut person, &parent).await, Vec::<String>::new(), "the lead got it");
}

/// A task end the subagent never took (it ended with no `SubagentStop`, say) goes to the lead
/// once no subagent of it runs, saying whose it was.
#[tokio::test]
async fn lane_report_subagent_mcp_a_bg_task_end_the_subagent_never_took_goes_to_the_lead() {
    let hub = hub();
    hub.set_bg_runner(daemon_env::bg_runner(), acpmux::bg_run::SEGMENT);
    let sock = socket(&hub, "bgswept").await;
    let mut person = Client::new(&hub);
    let gate = super::subagents::fifo("mcp-bgswept");
    let parent = super::subagents::parent_with_a_running_subagent(&hub, &mut person, &gate).await;
    subagent_bg_start(&sock, &parent, "toolu_01bgswept", 2).await;
    // Left for the subagent, which makes no more calls.
    let home = acpmux::config::home();
    let dir = acpmux::subagent_notice::agent_dir(&home, &parent, SUB).unwrap();
    tokio::time::timeout(WAIT, async {
        loop {
            let left = std::fs::read_dir(&dir)
                .into_iter()
                .flatten()
                .flatten()
                .any(|e| e.path().extension().is_some_and(|x| x == "json"));
            if left {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the task end was left for the subagent");
    assert_eq!(bg_ends(&mut person, &parent).await, Vec::<String>::new(), "the lead got it");
    std::fs::write(&gate, "go").unwrap();
    let deadline = Instant::now() + WAIT;
    let got = loop {
        let ends = bg_ends(&mut person, &parent).await;
        if !ends.is_empty() {
            break ends;
        }
        assert!(Instant::now() < deadline, "the lead got no task end");
        tokio::time::sleep(Duration::from_millis(50)).await;
    };
    assert_eq!(got.len(), 1, "{got:#?}");
    let t = &got[0];
    assert!(t.contains("bg-finding-2"), "{t}");
    assert!(t.contains("general-purpose subagent a0a68e7a") && t.contains("has ended"), "{t}");
}

/// Review of #39667: a cmux workflow runner a subagent started runs with that subagent's mark
/// (`ACPMUX_CALLER_SUBAGENT`, set by the daemon), and so does the acpmux MCP server it starts for
/// the script's tool calls, which carry no tool use id: its `send` names the subagent.
#[tokio::test]
async fn w5s_lane_report_subagent_mcp_a_marked_server_sends_as_the_subagent() {
    let hub = hub();
    let sock = socket(&hub, "marked").await;
    let mut person = Client::new(&hub);
    let parent = person.new_session("parent", json!({})).await;
    let lane = Client::as_session(&hub, &parent).await.new_session("wf-lane", json!({})).await;
    let scratch = std::env::temp_dir().join(format!("w5s-mcp-marked-{}", std::process::id()));
    std::fs::create_dir_all(&scratch).unwrap();
    let mut command = daemon_env::acpmux(&scratch);
    command
        .arg("acpmux-mcp")
        .env("ACPMUX_HOME", acpmux::config::home())
        .env("ACPMUX_SOCKET", &sock)
        .env("ACPMUX_SESSION_ID", &parent)
        .env(acpmux::hub::person::CALLER_TOKEN_ENV, acpmux::hub::person::caller_token(&parent))
        .env(acpmux::hub::person::CALLER_SOCKET_ENV, &sock)
        .env("ACPMUX_CALLER_SUBAGENT", MARK)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped());
    let requests = [
        json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion":
            "2025-06-18", "capabilities": {}, "clientInfo": {"name": "cmux", "version": "2"}}}),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
        // A workflow script's call: no `_meta`, so no tool use id.
        json!({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "send",
            "arguments": {"to": "wf-lane", "text": "workflow finding"}}}),
    ];
    let sent = tokio::task::spawn_blocking(move || {
        let mut child = command.spawn().unwrap();
        let mut stdin = child.stdin.take().unwrap();
        for request in requests {
            writeln!(stdin, "{request}").unwrap();
        }
        let mut lines = std::io::BufReader::new(child.stdout.take().unwrap()).lines();
        let result = loop {
            let line = lines.next().expect("an MCP reply").unwrap();
            let v: Value = serde_json::from_str(&line).unwrap();
            if v["id"] == 2 {
                break v["result"].clone();
            }
        };
        drop(stdin);
        let _ = child.kill();
        let _ = child.wait();
        result
    })
    .await
    .unwrap();
    assert_eq!(sent["isError"], false, "{sent}");
    super::subagents::turn_ended(&hub, &lane, 1).await;
    let page = person.ok("_acpmux/events", json!({"sessionId": lane, "limit": 5000})).await;
    let prompts: String = page["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["dir"] == "out" && e["kind"] == "session/prompt")
        .map(|e| e["msg"]["params"]["prompt"].to_string())
        .collect();
    assert!(prompts.contains("parent's general-purpose subagent a0a68e7a"), "{prompts}");
}

/// W5-M (b): a subagent's MCP `send` that goes to the send relay (no session here or on a peer)
/// names the subagent to the relay as a label (`ACPMUX_FROM_SUBAGENT`, `ACPMUX_FROM_LABEL`), as
/// the CLI's does (`cli/send_relay.rs`); the lead's own relayed send names none.
#[tokio::test]
async fn w5s_lane_report_subagent_mcp_relayed_send_names_the_subagent_as_a_label() {
    use std::os::unix::fs::PermissionsExt;
    let hub = hub();
    let sock = socket(&hub, "relay").await;
    let mut person = Client::new(&hub);
    let parent = person.new_session("parent", json!({})).await;
    // The server's own home: a config naming a relay that records what it was told.
    let home = std::env::temp_dir().join(format!("w5s-relay-home-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&home);
    std::fs::create_dir_all(&home).unwrap();
    std::fs::set_permissions(&home, std::fs::Permissions::from_mode(0o700)).unwrap();
    let labels = home.join("labels");
    let relay = home.join("relay");
    let script = format!(
        "#!/bin/sh\ncat >/dev/null\nprintf '%s|%s|%s\\n' \"${{ACPMUX_FROM-unset}}\" \"${{ACPMUX_FROM_SUBAGENT-unset}}\" \"${{ACPMUX_FROM_LABEL-unset}}\" >> '{}'\necho delivery-7\n",
        labels.display()
    );
    std::fs::write(&relay, script).unwrap();
    std::fs::set_permissions(&relay, std::fs::Permissions::from_mode(0o755)).unwrap();
    let config = json!({"sendRelay": {"argv": [relay, "send"]}});
    std::fs::write(home.join("config.json"), config.to_string()).unwrap();
    // What acpmux's PreToolUse hook records for the subagent's call (`bg_hook.rs`).
    acpmux::subagent_call::record(&home, &parent, "toolu_01relay", SUB, "general-purpose").unwrap();
    let send = json!({"to": "far-coordinator", "text": "relayed finding"});
    let meta = |id: &str| json!({"claudecode/toolUseId": id});
    let r = mcp_in(&home, &sock, &parent, "send", send.clone(), meta("toolu_01relay")).await;
    assert_eq!(r["isError"], false, "{r}");
    let r = mcp_in(&home, &sock, &parent, "send", send, meta("toolu_01lead")).await;
    assert_eq!(r["isError"], false, "{r}");
    let said = std::fs::read_to_string(&labels).unwrap_or_default();
    let said: Vec<&str> = said.lines().collect();
    let _ = std::fs::remove_dir_all(&home);
    assert_eq!(said.len(), 2, "{said:?}");
    assert!(!said[0].starts_with("unset|"), "the relay names a sender: {said:?}");
    let from = said[0].split('|').next().unwrap();
    assert_eq!(
        said,
        [
            format!("{from}|{MARK}|{from}'s general-purpose subagent a0a68e7a"),
            format!("{from}|unset|unset"),
        ],
        "the relay is told which subagent sent it, and the lead's own send names none"
    );
}

#[tokio::test]
async fn relay_mcp_preserves_explicit_message_class_and_clears_inherited_class() {
    use std::os::unix::fs::PermissionsExt;
    let hub = hub();
    let sock = socket(&hub, "class").await;
    let mut person = Client::new(&hub);
    let parent = person.new_session("parent", json!({})).await;
    let home = cmux_unix_socket::short_test_dir("relay-class");
    let home = home.path();
    let classes = home.join("classes");
    let relay = home.join("relay");
    std::fs::write(&relay, format!(
        "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' \"${{ACPMUX_SEND_CLASS-unset}}\" >> '{}'\necho delivery-class\n", classes.display()
    )).unwrap();
    std::fs::set_permissions(&relay, std::fs::Permissions::from_mode(0o755)).unwrap();
    std::fs::write(
        home.join("config.json"),
        json!({"sendRelay": {"argv": [relay, "send"]}}).to_string(),
    )
    .unwrap();
    for value in ["block", "question", "result", "fyi", "blocker", "action"] {
        let r = mcp_in(
            home,
            &sock,
            &parent,
            "send",
            json!({"to": "far-coordinator", "text": "classed", "class": value}),
            json!({}),
        )
        .await;
        assert_eq!(r["isError"], false, "{r}");
    }
    let r = mcp_in(
        home,
        &sock,
        &parent,
        "send",
        json!({"to": "far-coordinator", "text": "unclassed"}),
        json!({}),
    )
    .await;
    assert_eq!(r["isError"], false, "{r}");
    assert_eq!(
        std::fs::read_to_string(&classes).unwrap(),
        "block\nquestion\nresult\nfyi\nblock\nresult\nunset\n"
    );
    let r = mcp_in(
        home,
        &sock,
        &parent,
        "send",
        json!({"to": "far-coordinator", "text": "invalid", "class": "urgent"}),
        json!({}),
    )
    .await;
    assert_eq!(r["isError"], true, "{r}");
    assert_eq!(std::fs::read_to_string(classes).unwrap().lines().count(), 7);
}
