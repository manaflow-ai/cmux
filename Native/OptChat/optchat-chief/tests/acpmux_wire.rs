//! The real acpmux port against a fake acpmux daemon on a Unix socket: the
//! link connects, routes notifications, and one turn runs over the wire.

use crate::common;

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex};

use optchat_chief::acpmux::{Acpmux, AgentEvent, AgentPort, Preset, SessionSpec};
use optchat_chief::prompt::turn_blocks;
use optchat_chief::turn::{self, Interrupt, TurnStart};
use serde_json::{Value, json};

/// The events one prompt records, in the shapes acpmux stores them.
fn turn_events(prompt_id: &str) -> Vec<Value> {
    let update = |kind: &str, mut u: Value| {
        u["sessionUpdate"] = json!(kind);
        (
            kind.to_owned(),
            "in",
            json!({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "agent-1", "update": u}}),
        )
    };
    let raw = vec![
        (
            "user_message".to_owned(),
            "mux",
            json!({"promptId": prompt_id, "text": "..."}),
        ),
        (
            "turn_started".to_owned(),
            "mux",
            json!({"promptId": prompt_id}),
        ),
        update(
            "agent_message_chunk",
            json!({"content": {"type": "text", "text": "Reading."}}),
        ),
        update(
            "agent_thought_chunk",
            json!({"content": {"type": "text", "text": "hmm"}}),
        ),
        update(
            "tool_call",
            json!({"toolCallId": "tc1", "title": "Read x", "status": "in_progress", "rawInput": {"path": "x"}, "_meta": {"claude": {"tool": "Read"}}}),
        ),
        update(
            "tool_call_update",
            json!({"toolCallId": "tc1", "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": "x holds 1"}}]}),
        ),
        update(
            "agent_message_chunk",
            json!({"content": {"type": "text", "text": "x is 1."}}),
        ),
        (
            "turn_end".to_owned(),
            "mux",
            json!({"stopReason": "end_turn"}),
        ),
    ];
    raw.into_iter()
        .enumerate()
        .map(|(i, (kind, dir, msg))| json!({"seq": i + 1, "at": 1, "dir": dir, "kind": kind, "msg": msg}))
        .collect()
}

/// One fake model: the reasoning levels its session offers and what
/// `_acpmux/models` has learned so far.
#[derive(Clone, Copy)]
struct FakeModel {
    harness: &'static str,
    id: &'static str,
    /// Levels the model's session `configOptions` offers (empty: none).
    choices: &'static [&'static str],
    /// False: a bundled or pre-probe catalog row with no `efforts` yet.
    catalog_efforts: bool,
}

impl FakeModel {
    const fn new(
        harness: &'static str,
        id: &'static str,
        choices: &'static [&'static str],
    ) -> Self {
        Self {
            harness,
            id,
            choices,
            catalog_efforts: true,
        }
    }

    const fn unprobed(
        harness: &'static str,
        id: &'static str,
        choices: &'static [&'static str],
    ) -> Self {
        Self {
            harness,
            id,
            choices,
            catalog_efforts: false,
        }
    }
}

/// OpenCode's picker: `big-pickle` declares no efforts, Claude models do.
const OPENCODE_MODELS: &[FakeModel] = &[
    FakeModel::new("opencode", "opencode/big-pickle", &[]),
    FakeModel::new(
        "opencode",
        "opencode/claude-sonnet-5-5",
        &["low", "medium", "high"],
    ),
];

/// A model that takes only some levels (no `medium`).
const LIMITED_EFFORT_MODELS: &[FakeModel] = &[FakeModel::new(
    "opencode",
    "opencode/limited",
    &["low", "high"],
)];

/// A model whose bundled/pre-probe catalog row omits `efforts` even though
/// its session does offer them.
const UNPROBED_CATALOG_MODELS: &[FakeModel] = &[FakeModel::unprobed(
    "opencode",
    "opencode/claude-opus-5-5",
    &["low", "high"],
)];

/// The fake harness's model row for a session (None: its first model is the
/// default), matching an exact id, a `<head>/<model>` id, or a bare alias.
fn fake_model<'a>(
    models: &'a [FakeModel],
    harness: Option<&str>,
    requested: Option<&str>,
) -> Option<&'a FakeModel> {
    let harness = harness?;
    match requested {
        None => models.iter().find(|m| m.harness == harness),
        Some(asked) => models.iter().find(|m| {
            m.harness == harness
                && (m.id == asked
                    || m.id.ends_with(&format!("/{asked}"))
                    || asked.ends_with(&format!("/{}", m.id)))
        }),
    }
}

fn serve(listener: UnixListener, requests: Arc<Mutex<Vec<Value>>>, fail_presets: bool) {
    serve_with(listener, requests, fail_presets, &[], &[]);
}

/// The first of `set`'s keys (in acpmux's order: sorted) that a daemon
/// knowing none of `unknown` refuses.
fn refused_key(set: &Value, unknown: &[&str]) -> Option<String> {
    let mut keys: Vec<&String> = set.as_object()?.keys().collect();
    keys.sort();
    keys.into_iter()
        .find(|k| unknown.contains(&k.as_str()))
        .cloned()
}

/// `unknown`: preset keys this acpmux does not know (`args` before #17283,
/// `systemPrompt` before the preset system prompt), refused as its
/// `_acpmux/presets` handler does ("unknown preset key").
fn serve_with(
    listener: UnixListener,
    requests: Arc<Mutex<Vec<Value>>>,
    fail_presets: bool,
    unknown: &'static [&'static str],
    models: &'static [FakeModel],
) {
    std::thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            let requests = requests.clone();
            std::thread::spawn(move || {
                let mut out = conn.try_clone().unwrap();
                let mut events: Vec<Value> = Vec::new();
                let mut send = |v: Value| writeln!(out, "{v}").unwrap();
                for line in BufReader::new(conn).lines() {
                    let Ok(line) = line else { return };
                    let req: Value = serde_json::from_str(&line).unwrap();
                    requests.lock().unwrap().push(req.clone());
                    let id = req["id"].clone();
                    let reply =
                        |result: Value| json!({"jsonrpc": "2.0", "id": id, "result": result});
                    match req["method"].as_str().unwrap() {
                        "_acpmux/watch" => {
                            send(reply(json!({})));
                            send(
                                json!({"jsonrpc": "2.0", "method": "_acpmux/session_changed", "params": {"sessionId": "c9", "session": {"sessionId": "c9", "name": "kid", "status": "running", "tags": {"mux.parent": "optchat-chief"}}}}),
                            );
                            // A turn Claude Code ran on its own in a session no
                            // turn of this host runs (acpmux SessionEvent shape).
                            send(
                                json!({"jsonrpc": "2.0", "method": "_acpmux/event", "params": {"sessionId": "kept-1", "seq": 9, "dir": "mux", "kind": "background_turn", "msg": {"state": "ended", "id": "b1", "trigger": "task_notification", "reason": "result"}}}),
                            );
                        }
                        "_acpmux/sessions" => send(reply(
                            json!({"sessions": [{"sessionId": "old", "name": "x", "status": "idle"}]}),
                        )),
                        "_acpmux/models" => {
                            let mut harnesses: Vec<Value> = Vec::new();
                            for fake in models {
                                let mut row = json!({"id": fake.id, "name": fake.id});
                                if fake.catalog_efforts && !fake.choices.is_empty() {
                                    row["efforts"] = json!(fake.choices);
                                }
                                if !fake.catalog_efforts {
                                    row["curated"] = json!(true);
                                }
                                match harnesses
                                    .iter_mut()
                                    .find(|h| h["harness"].as_str() == Some(fake.harness))
                                {
                                    Some(h) => h["models"].as_array_mut().unwrap().push(row),
                                    None => harnesses
                                        .push(json!({"harness": fake.harness, "models": [row]})),
                                }
                            }
                            send(reply(json!({"harnesses": harnesses})));
                        }
                        "session/new" => {
                            let meta = &req["params"]["_meta"]["acpmux"];
                            let harness = meta["harness"].as_str();
                            let requested = meta["model"].as_str();
                            let fake = fake_model(models, harness, requested);
                            let effort = meta.get("effort").and_then(Value::as_str);
                            if let (Some(effort), Some(choices)) = (effort, fake.map(|m| m.choices))
                                && !choices.contains(&effort)
                            {
                                // acpmux's wrapper for a model that takes no
                                // effort or refuses this level.
                                send(
                                    json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": format!("effort {effort:?} for {}: Invalid params", harness.unwrap_or(""))}}),
                                );
                            } else {
                                let mut answer = json!({"sessionId": "s-1"});
                                let mut options: Vec<Value> = Vec::new();
                                let model = fake.map(|m| m.id).or(requested);
                                if let Some(model) = model {
                                    options.push(json!({
                                        "id": "model", "name": "Model",
                                        "category": "model", "type": "select",
                                        "currentValue": model,
                                        "options": [{"value": model, "name": model}],
                                    }));
                                }
                                if let Some(choices) = fake.map(|m| m.choices)
                                    && !choices.is_empty()
                                {
                                    options.push(json!({
                                        "id": "effort", "name": "Effort",
                                        "category": "thought_level", "type": "select",
                                        "currentValue": choices[0],
                                        "options": choices.iter().map(|c| json!({"value": c, "name": c})).collect::<Vec<_>>(),
                                    }));
                                }
                                let harness = meta["harness"].as_str();
                                let speed = match harness {
                                    Some("codex" | "codex-sr2")
                                        if meta["model"] == "gpt-6-astra" =>
                                    {
                                        "priority"
                                    }
                                    Some("codex-app-server") => "priority",
                                    Some("codex-acp") => "fast",
                                    Some("codex-old" | "claude-sr") => "on",
                                    Some("grok") => "true",
                                    _ => "",
                                };
                                if !speed.is_empty() {
                                    options.push(json!({"id":if speed == "true" {"fast"} else {"fast-mode"},"options":[
                                        {"value":"off"}, {"value":speed}, {"value":"ultrafast"}
                                    ]}));
                                }
                                if !options.is_empty() {
                                    answer["configOptions"] = json!(options);
                                }
                                send(reply(answer));
                            }
                        }
                        // A selected peer's response names its provenance; old
                        // daemons answered with the local catalog and no marker.
                        method @ ("_acpmux/harnesses" | "_acpmux/harness/health") => {
                            let mut result = if method == "_acpmux/harnesses" {
                                common::catalog()
                            } else {
                                json!({"harnesses": []})
                            };
                            match req["params"]["_meta"]["acpmux"]["peer"].as_str() {
                                Some("mini") => result["peer"] = json!("mini"),
                                Some("wrong-marker") => result["peer"] = json!("elsewhere"),
                                _ => {}
                            }
                            send(reply(result));
                        }
                        "_acpmux/presets"
                            if refused_key(&req["params"]["set"], unknown).is_some() =>
                        {
                            let key = refused_key(&req["params"]["set"], unknown).unwrap();
                            send(
                                json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": format!("unknown preset key {key:?}; use harness, model, effort, policy, env, args, description")}}),
                            )
                        }
                        "_acpmux/presets" if fail_presets => send(
                            json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32601, "message": "Method not found: _acpmux/presets"}}),
                        ),
                        // A steer: acpmux answers once the harness read it, or
                        // refuses when the session cannot steer now.
                        "session/prompt"
                            if req["params"]["_meta"]["acpmux"]["steer"] == json!(true) =>
                        {
                            if req["params"]["prompt"][0]["text"] == "refuse" {
                                send(
                                    json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": "steer.unavailable: the session has no running turn that its agent can steer"}}),
                                );
                            } else {
                                send(reply(
                                    json!({"stopReason": "steered", "_meta": {"acpmux": {"steer": true}}}),
                                ));
                            }
                        }
                        "session/prompt" => {
                            let prompt_id = req["params"]["_meta"]["acpmux"]["promptId"]
                                .as_str()
                                .unwrap()
                                .to_owned();
                            events = turn_events(&prompt_id);
                            for e in &events {
                                if e["dir"] == "in" {
                                    let mut params = e["msg"]["params"].clone();
                                    params["sessionId"] = json!("s-1");
                                    params["_meta"] =
                                        json!({"acpmux": {"seq": e["seq"], "kind": e["kind"]}});
                                    send(
                                        json!({"jsonrpc": "2.0", "method": "session/update", "params": params}),
                                    );
                                } else {
                                    let mut ev = e.clone();
                                    ev["sessionId"] = json!("s-1");
                                    send(
                                        json!({"jsonrpc": "2.0", "method": "_acpmux/event", "params": ev}),
                                    );
                                }
                            }
                            send(reply(json!({"stopReason": "end_turn"})));
                        }
                        "_acpmux/events" => {
                            let after = req["params"]["afterSeq"].as_u64().unwrap();
                            let page: Vec<Value> = events
                                .iter()
                                .filter(|e| e["seq"].as_u64().unwrap() > after)
                                .cloned()
                                .collect();
                            send(reply(json!({"events": page})));
                        }
                        _ => send(reply(json!({}))),
                    }
                }
            });
        }
    });
}

#[test]
fn a_turn_over_the_acpmux_wire() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );

    let acpmux = Acpmux::new(socket, None, Vec::new());
    let (tx, rx) = channel();
    let sink_tx = Mutex::new(tx);
    acpmux.spawn_link(
        Arc::new(move |e| sink_tx.lock().unwrap().send(e).unwrap()),
        Arc::new(|_: &str| {}),
    );
    let mut seen = Vec::new();
    while !seen.iter().any(|e| matches!(e, AgentEvent::Up(_))) {
        seen.push(rx.recv_timeout(common::WAIT).unwrap());
    }
    assert!(
        seen.iter()
            .any(|e| matches!(e, AgentEvent::SessionChanged(s) if s.session_id == "c9")),
        "session_changed reaches the brain"
    );
    while !seen
        .iter()
        .any(|e| matches!(e, AgentEvent::BackgroundTurn { .. }))
    {
        seen.push(rx.recv_timeout(common::WAIT).unwrap());
    }
    assert!(
        seen.iter().any(
            |e| matches!(e, AgentEvent::BackgroundTurn { session_id, state }
            if session_id == "kept-1" && state == "ended")
        ),
        "a background turn's end in an idle session reaches the brain"
    );
    assert!(seen.iter().any(
        |e| matches!(e, AgentEvent::Up(list) if list.len() == 1 && list[0].session_id == "old")
    ));

    let chat = common::open_chat(&dir.path().join("chat"));
    let start = TurnStart {
        system_prompt: None,
        key: "turn:optchat:0".into(),
        prompt_id: "optchat:0".into(),
        session: SessionSpec {
            name: "optchat-0".into(),
            cwd: dir.path().join("session"),
            harness: "claude-sr".into(),
            policy: "approve-all".into(),
            model: None,
            effort: None,
            preset: None,
            tags: Default::default(),
            env: Default::default(),
            fast: false,
            peer: None,
            stop_condition: None,
        },
        blocks: turn_blocks("<chat>\n</chat>", &["what is x?".into()]),
        limit: None,
        idle_limit: None,
        ..Default::default()
    };
    let outcome = turn::run(
        &*acpmux,
        &chat,
        &start,
        &Interrupt::new(),
        &|_| {},
        &|_, _| {},
        &optchat_chief::trace::Trace::off(),
    );
    assert_eq!(outcome.reply.as_deref(), Some("x is 1."));
    assert_eq!(outcome.error, None);
    let log: Vec<(String, String)> = (0..chat.status().messages)
        .map(|i| {
            let (k, t) = chat.message(i).unwrap();
            (k.as_str().to_owned(), t)
        })
        .collect();
    assert_eq!(
        log,
        vec![
            ("talk".to_string(), "Reading.".to_string()),
            ("tool".to_string(), "Read {\"path\":\"x\"}".to_string()),
            ("echo".to_string(), "x holds 1".to_string()),
            ("talk".to_string(), "x is 1.".to_string()),
        ]
    );
    let requests = requests.lock().unwrap();
    let find = |m: &str| requests.iter().find(|r| r["method"] == m).cloned().unwrap();
    let new = find("session/new");
    assert_eq!(new["params"]["cwd"], json!(dir.path().join("session")));
    assert_eq!(
        new["params"]["_meta"]["acpmux"],
        json!({"name": "optchat-0", "harness": "claude-sr", "policy": "approve-all", "tags": {"priority": "interactive"}})
    );
    let prompt = find("session/prompt");
    assert_eq!(prompt["params"]["sessionId"], "s-1");
    assert_eq!(prompt["params"]["_meta"]["acpmux"]["promptId"], "optchat:0");
    assert_eq!(prompt["params"]["prompt"][2]["text"], "what is x?");
    assert_eq!(
        find("_acpmux/kill")["params"],
        json!({"sessionId": "s-1", "purge": true})
    );
}

fn connect(acpmux: &Arc<Acpmux>) {
    let (tx, rx) = channel();
    let sink_tx = Mutex::new(tx);
    acpmux.spawn_link(
        Arc::new(move |e| {
            let _ = sink_tx.lock().unwrap().send(e);
        }),
        Arc::new(|_: &str| {}),
    );
    loop {
        if matches!(rx.recv_timeout(common::WAIT).unwrap(), AgentEvent::Up(_)) {
            return;
        }
    }
}

#[test]
fn retiring_an_unverified_session_keeps_the_journal_until_read() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);
    acpmux.stop_preserving_history("s-1").unwrap();
    acpmux.events("s-1", 0).unwrap();
    acpmux.end_session("s-1").unwrap();
    let relevant: Vec<_> = requests
        .lock()
        .unwrap()
        .iter()
        .filter(|r| r["params"]["sessionId"] == "s-1")
        .map(|r| (r["method"].clone(), r["params"]["purge"].clone()))
        .collect();
    assert_eq!(
        relevant,
        vec![
            (json!("_acpmux/kill"), json!(false)),
            (json!("_acpmux/events"), Value::Null),
            (json!("_acpmux/kill"), json!(true)),
        ]
    );
}

fn compactor_preset() -> Preset {
    Preset {
        name: "optchat-compact-1a2b3c4d".into(),
        harness: "claude-sr".into(),
        env: [(
            "CLAUDE_CONFIG_DIR".to_owned(),
            "/h/optchat/compactor-claude".to_owned(),
        )]
        .into(),
        args: vec!["--tools".into(), "".into()],
        system_prompt: None,
    }
}

fn compactor_session(dir: &std::path::Path) -> SessionSpec {
    SessionSpec {
        name: "optchat-compact-1a2b3c4d-0-0".into(),
        cwd: dir.to_owned(),
        harness: "claude-sr".into(),
        policy: "deny-all".into(),
        model: Some("claude-sonnet-5-5".into()),
        effort: None,
        preset: Some("optchat-compact-1a2b3c4d".into()),
        tags: Default::default(),
        env: Default::default(),
        fast: false,
        peer: None,
        stop_condition: None,
    }
}

// Audit round 3, M1: a session that names a preset never starts without it
// (no fallback to the user's ~/.claude).
#[test]
fn a_session_that_requires_a_preset_refuses_to_start_without_it() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(UnixListener::bind(&socket).unwrap(), requests.clone(), true);
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    let error = acpmux
        .new_session(&compactor_session(dir.path()))
        .unwrap_err();
    assert!(error.contains("preset"), "{error}");
    assert!(
        !requests
            .lock()
            .unwrap()
            .iter()
            .any(|r| r["method"] == "session/new"),
        "no session/new without the preset"
    );
}

#[test]
fn a_required_preset_is_installed_and_named_in_session_new() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    assert_eq!(
        acpmux.new_session(&compactor_session(dir.path())),
        Ok("s-1".into())
    );
    let requests = requests.lock().unwrap();
    let preset = requests
        .iter()
        .find(|r| r["method"] == "_acpmux/presets")
        .unwrap();
    assert_eq!(preset["params"]["name"], "optchat-compact-1a2b3c4d");
    assert_eq!(
        preset["params"]["set"]["env"]["CLAUDE_CONFIG_DIR"],
        "/h/optchat/compactor-claude"
    );
    let new = requests
        .iter()
        .find(|r| r["method"] == "session/new")
        .unwrap();
    assert_eq!(
        new["params"]["_meta"]["acpmux"]["preset"],
        "optchat-compact-1a2b3c4d"
    );
    assert!(new["params"]["_meta"]["acpmux"].get("effort").is_none());
}

// The port's turn preset belongs to the harness family it was installed for:
// a session on another family (an ACP harness, opencode) must not inherit
// Claude Code's args and system prompt. acpmux refuses both there ("only
// Claude Code harnesses take preset args"), so an engine swapped to opencode
// failed every turn at session/new.
#[test]
fn another_harness_family_never_inherits_the_turn_preset() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let claude_turn = Preset {
        name: "optchat-chief-1a2b3c4d".into(),
        harness: "claude".into(),
        env: Default::default(),
        args: vec!["--tools".into(), String::new()],
        system_prompt: Some("the Chief's system text".into()),
    };
    let acpmux = Acpmux::new(socket, Some(claude_turn), Vec::new());
    connect(&acpmux);
    let mut spec = compactor_session(dir.path());
    spec.name = "optchat-1a2b3c4d-0".into();
    spec.harness = "opencode".into();
    spec.preset = None;
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    let requests = requests.lock().unwrap();
    let new = requests
        .iter()
        .find(|r| r["method"] == "session/new")
        .unwrap();
    assert!(
        new["params"]["_meta"]["acpmux"].get("preset").is_none(),
        "an opencode session starts without Claude's preset: {new}"
    );
}

// A model that declares no effort refuses it at session/new (cursor and
// opencode: `effort "medium" for opencode: Invalid params`). The session
// runs on the model's own level, and later sessions on that model send none.
#[test]
fn a_harness_that_refuses_effort_starts_on_its_own_level() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &[],
        OPENCODE_MODELS,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);
    let mut spec = compactor_session(dir.path());
    spec.name = "optchat-1a2b3c4d-0".into();
    spec.harness = "opencode".into();
    spec.model = Some("opencode/big-pickle".into());
    spec.preset = None;
    spec.effort = Some("medium".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    {
        let requests = requests.lock().unwrap();
        let sent: Vec<&Value> = requests
            .iter()
            .filter(|r| r["method"] == "session/new")
            .collect();
        assert_eq!(sent.len(), 2, "one refused attempt, then one retry");
        assert!(sent[0]["params"]["_meta"]["acpmux"].get("effort").is_some());
        assert!(sent[1]["params"]["_meta"]["acpmux"].get("effort").is_none());
    }
    // The model is remembered: the next session sends no effort at all.
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    let requests = requests.lock().unwrap();
    let sent: Vec<&Value> = requests
        .iter()
        .filter(|r| r["method"] == "session/new")
        .collect();
    assert_eq!(sent.len(), 3);
    assert!(sent[2]["params"]["_meta"]["acpmux"].get("effort").is_none());
}

// One refused effort must not disable effort for every later model on the
// harness: opencode's big-pickle declares no choices, its Claude models do.
#[test]
fn an_effort_refusal_is_scoped_to_the_model_without_choices() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &[],
        OPENCODE_MODELS,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);
    let mut spec = compactor_session(dir.path());
    spec.name = "optchat-1a2b3c4d-0".into();
    spec.harness = "opencode".into();
    spec.model = Some("opencode/big-pickle".into());
    spec.preset = None;
    spec.effort = Some("medium".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    // Switch to a model on the same harness that supports effort.
    spec.model = Some("opencode/claude-sonnet-5-5".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    let requests = requests.lock().unwrap();
    let sent: Vec<&Value> = requests
        .iter()
        .filter(|r| r["method"] == "session/new")
        .collect();
    assert_eq!(
        sent.len(),
        3,
        "big-pickle refused once then retried; the supported model starts directly"
    );
    assert!(sent[0]["params"]["_meta"]["acpmux"].get("effort").is_some());
    assert!(sent[1]["params"]["_meta"]["acpmux"].get("effort").is_none());
    assert_eq!(
        sent[2]["params"]["_meta"]["acpmux"]["model"],
        json!("opencode/claude-sonnet-5-5")
    );
    assert_eq!(
        sent[2]["params"]["_meta"]["acpmux"]["effort"],
        json!("medium"),
        "a refused effort on one model must not strip effort from another model"
    );
}

// The refusal can also mean this level is unsupported (not that the model
// takes no effort): a later supported level on the same model still goes out.
#[test]
fn an_unsupported_effort_level_is_not_remembered_for_the_model() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &[],
        LIMITED_EFFORT_MODELS,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);
    let mut spec = compactor_session(dir.path());
    spec.name = "optchat-1a2b3c4d-0".into();
    spec.harness = "opencode".into();
    spec.model = Some("opencode/limited".into());
    spec.preset = None;
    spec.effort = Some("medium".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    spec.effort = Some("low".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    let requests = requests.lock().unwrap();
    let sent: Vec<&Value> = requests
        .iter()
        .filter(|r| r["method"] == "session/new")
        .collect();
    assert_eq!(sent.len(), 3);
    assert_eq!(sent[0]["params"]["_meta"]["acpmux"]["effort"], "medium");
    assert!(sent[1]["params"]["_meta"]["acpmux"].get("effort").is_none());
    assert_eq!(
        sent[2]["params"]["_meta"]["acpmux"]["effort"],
        json!("low"),
        "an unsupported level must not disable a level the model supports"
    );
}

// A bundled or pre-probe catalog row may omit `efforts` before acpmux has
// learned the model's levels. The session's own options still show them, so
// an unsupported level must not cache the model as taking no effort.
#[test]
fn a_pre_probe_catalog_row_without_efforts_keeps_a_supported_level() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &[],
        UNPROBED_CATALOG_MODELS,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);
    let mut spec = compactor_session(dir.path());
    spec.name = "optchat-1a2b3c4d-0".into();
    spec.harness = "opencode".into();
    spec.model = Some("opencode/claude-opus-5-5".into());
    spec.preset = None;
    spec.effort = Some("medium".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    spec.effort = Some("low".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    let requests = requests.lock().unwrap();
    let sent: Vec<&Value> = requests
        .iter()
        .filter(|r| r["method"] == "session/new")
        .collect();
    assert_eq!(sent.len(), 3);
    assert_eq!(sent[0]["params"]["_meta"]["acpmux"]["effort"], "medium");
    assert!(sent[1]["params"]["_meta"]["acpmux"].get("effort").is_none());
    assert_eq!(
        sent[2]["params"]["_meta"]["acpmux"]["effort"],
        json!("low"),
        "a pre-probe catalog row without efforts proves nothing about the session's levels"
    );
}

// A model named by its bare alias still resolves to the full id the session
// reports; caching that alias never suppresses a different model's effort.
#[test]
fn a_model_alias_caches_only_that_model() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &[],
        OPENCODE_MODELS,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);
    let mut spec = compactor_session(dir.path());
    spec.name = "optchat-1a2b3c4d-0".into();
    spec.harness = "opencode".into();
    spec.model = Some("big-pickle".into());
    spec.preset = None;
    spec.effort = Some("medium".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    spec.model = Some("opencode/claude-sonnet-5-5".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    let requests = requests.lock().unwrap();
    let sent: Vec<&Value> = requests
        .iter()
        .filter(|r| r["method"] == "session/new")
        .collect();
    assert_eq!(sent.len(), 4);
    assert!(sent[0]["params"]["_meta"]["acpmux"].get("effort").is_some());
    assert!(sent[1]["params"]["_meta"]["acpmux"].get("effort").is_none());
    assert!(sent[2]["params"]["_meta"]["acpmux"].get("effort").is_none());
    assert_eq!(
        sent[3]["params"]["_meta"]["acpmux"]["effort"],
        json!("medium"),
        "the alias's refusal must not strip the supported model's effort"
    );
}

// A session naming no model uses the harness default: never cache that
// decision under the harness or an empty model, so a later named model keeps
// its supported effort.
#[test]
fn an_unnamed_default_model_does_not_cache_effort_for_another_model() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve_with(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
        &[],
        OPENCODE_MODELS,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);
    let mut spec = compactor_session(dir.path());
    spec.name = "optchat-1a2b3c4d-0".into();
    spec.harness = "opencode".into();
    spec.model = None;
    spec.preset = None;
    spec.effort = Some("medium".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    spec.model = Some("opencode/claude-sonnet-5-5".into());
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    let requests = requests.lock().unwrap();
    let sent: Vec<&Value> = requests
        .iter()
        .filter(|r| r["method"] == "session/new")
        .collect();
    assert_eq!(sent.len(), 5);
    assert!(sent[0]["params"]["_meta"]["acpmux"].get("effort").is_some());
    assert!(sent[1]["params"]["_meta"]["acpmux"].get("effort").is_none());
    assert!(sent[2]["params"]["_meta"]["acpmux"].get("effort").is_some());
    assert!(sent[3]["params"]["_meta"]["acpmux"].get("effort").is_none());
    assert_eq!(
        sent[4]["params"]["_meta"]["acpmux"]["effort"],
        json!("medium"),
        "the unnamed default's refusal must not strip a named model's effort"
    );
}

// The compactor's cached layout needs preset args: a daemon that refuses the
// key still gets the preset (without args), and the port says args are off,
// so the compactor keeps the old layout.
#[test]
fn preset_args_are_sent_and_feature_detected() {
    for old in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("acpmux.sock");
        let requests = Arc::new(Mutex::new(Vec::new()));
        serve_with(
            UnixListener::bind(&socket).unwrap(),
            requests.clone(),
            false,
            if old { &["args"] } else { &[] },
            &[],
        );
        let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
        connect(&acpmux);
        assert_eq!(acpmux.preset_args("optchat-compact-1a2b3c4d"), !old);
        assert_eq!(
            acpmux.new_session(&compactor_session(dir.path())),
            Ok("s-1".into()),
            "the preset is installed either way"
        );
        let requests = requests.lock().unwrap();
        let sets: Vec<&Value> = requests
            .iter()
            .filter(|r| r["method"] == "_acpmux/presets")
            .collect();
        assert_eq!(sets[0]["params"]["set"]["args"], json!(["--tools", ""]));
        if old {
            assert_eq!(sets.len(), 2, "installed again without args");
            assert!(sets[1]["params"]["set"].get("args").is_none());
        } else {
            assert_eq!(sets.len(), 1);
        }
    }
}

// The cached layout needs the preset `systemPrompt` (acpmux writes the text
// into its own preset directory and checks its sha256 at every session
// start): it is sent at install and replaced by `set_system_prompt`; a
// daemon that refuses the key still gets the preset (without it), and the
// port says so, so the turns and the compactor keep the old layout.
#[test]
fn a_preset_system_prompt_is_installed_replaced_and_feature_detected() {
    let cases: [(&'static [&'static str], bool, bool); 3] = [
        (&[], true, true),
        (&["systemPrompt"], false, true),
        (&["args", "systemPrompt"], false, false),
    ];
    for (unknown, prompt, args) in cases {
        let dir = tempfile::tempdir().unwrap();
        let socket = dir.path().join("acpmux.sock");
        let requests = Arc::new(Mutex::new(Vec::new()));
        serve_with(
            UnixListener::bind(&socket).unwrap(),
            requests.clone(),
            false,
            unknown,
            &[],
        );
        let preset = Preset {
            system_prompt: Some("seed".into()),
            ..compactor_preset()
        };
        let acpmux = Acpmux::new(socket, None, vec![preset]);
        connect(&acpmux);
        let name = "optchat-compact-1a2b3c4d";
        assert_eq!(acpmux.system_prompt(name), prompt, "{unknown:?}");
        assert_eq!(acpmux.preset_args(name), args, "{unknown:?}");
        {
            let requests = requests.lock().unwrap();
            let first = requests
                .iter()
                .find(|r| r["method"] == "_acpmux/presets")
                .unwrap();
            assert_eq!(first["params"]["set"]["systemPrompt"], "seed");
        }
        let set = acpmux.set_system_prompt(name, "HEAD of the view");
        if prompt {
            assert_eq!(set, Ok(()));
            let requests = requests.lock().unwrap();
            let last = requests
                .iter()
                .rfind(|r| r["method"] == "_acpmux/presets")
                .unwrap();
            assert_eq!(
                last["params"],
                json!({"name": name, "set": {"systemPrompt": "HEAD of the view"}})
            );
        } else {
            assert!(set.is_err(), "{unknown:?}");
        }
        assert_eq!(
            acpmux.new_session(&compactor_session(dir.path())),
            Ok("s-1".into()),
            "the preset is installed either way"
        );
    }
}

// The durable-sessions lead excludes the Chief's own sessions by tag: a
// session with tags gets them right after session/new (`_acpmux/tag`); a
// session without (a child) sends none.
#[test]
fn session_tags_are_set_right_after_session_new() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    let tags = optchat_chief::acpmux::chief_tags("1a2b3c4d", "compactor");
    let spec = SessionSpec {
        tags: tags.clone(),
        ..compactor_session(dir.path())
    };
    assert_eq!(acpmux.new_session(&spec), Ok("s-1".into()));
    assert_eq!(
        acpmux.new_session(&compactor_session(dir.path())),
        Ok("s-1".into())
    );
    let requests = requests.lock().unwrap();
    let methods: Vec<&str> = requests
        .iter()
        .map(|r| r["method"].as_str().unwrap())
        .filter(|m| *m == "session/new" || *m == "_acpmux/tag")
        .collect();
    assert_eq!(methods, vec!["session/new", "_acpmux/tag", "session/new"]);
    let tag = requests
        .iter()
        .find(|r| r["method"] == "_acpmux/tag")
        .unwrap();
    assert_eq!(
        tag["params"],
        json!({"sessionId": "s-1", "set": {"cmux.chief": "1a2b3c4d", "cmux.chief.role": "compactor"}})
    );
}

/// At start the host reads acpmux's harness metadata on a connection of its
/// own (`_acpmux/harnesses`), the source of every harness family.
#[test]
fn query_harnesses_reads_the_daemons_harness_metadata() {
    use optchat_chief::acpmux::{Family, harness_family, query_harnesses};
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let methods = Arc::new(Mutex::new(Vec::<String>::new()));
    let seen = methods.clone();
    std::thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            let mut out = conn.try_clone().unwrap();
            for line in BufReader::new(conn).lines() {
                let Ok(line) = line else { break };
                let req: Value = serde_json::from_str(&line).unwrap();
                let method = req["method"].as_str().unwrap().to_owned();
                seen.lock().unwrap().push(method.clone());
                let result = match method.as_str() {
                    "_acpmux/harnesses" => json!({"harnesses": {
                        "claude-sr": {"kind": "claude-stdio", "argv": ["sr", "claude", "proxy"], "family": "claude"},
                        "codex": {"argv": ["/x/codex-acp"], "family": "codex"},
                    }, "defaultHarness": "claude-sr"}),
                    _ => json!({}),
                };
                writeln!(
                    out,
                    "{}",
                    json!({"jsonrpc": "2.0", "id": req["id"], "result": result})
                )
                .unwrap();
            }
        }
    });
    let answer = query_harnesses(&socket, &|_: &str| {}).unwrap();
    assert_eq!(harness_family(&answer, "codex"), Ok(Family::Codex));
    assert_eq!(harness_family(&answer, "claude-sr"), Ok(Family::Claude));
    assert_eq!(
        *methods.lock().unwrap(),
        vec!["initialize".to_owned(), "_acpmux/harnesses".to_owned()]
    );
}

#[test]
fn selected_peer_catalog_and_login_reads_require_the_matching_machine_marker() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, Vec::new());
    connect(&acpmux);

    for peer in ["missing-marker", "wrong-marker"] {
        assert!(
            acpmux.harness_catalog_on(Some(peer)).is_err(),
            "accepted {peer} catalog"
        );
        assert!(
            acpmux.harness_health_on(Some(peer)).is_err(),
            "accepted {peer} logins"
        );
    }
    let catalog = acpmux.harness_catalog_on(Some("mini")).unwrap();
    assert_eq!(catalog["peer"], "mini");
    assert_eq!(catalog["harnesses"], common::catalog()["harnesses"]);
    assert_eq!(
        acpmux.harness_health_on(Some("mini")).unwrap(),
        json!({"peer": "mini", "harnesses": []})
    );
    assert_eq!(acpmux.harness_catalog_on(None).unwrap(), common::catalog());
    assert_eq!(
        acpmux.harness_health_on(None).unwrap(),
        json!({"harnesses": []})
    );

    let requests = requests.lock().unwrap();
    for method in ["_acpmux/harnesses", "_acpmux/harness/health"] {
        let params: Vec<&Value> = requests
            .iter()
            .filter(|request| request["method"] == method)
            .map(|request| &request["params"])
            .collect();
        assert_eq!(
            params,
            vec![
                &json!({"_meta": {"acpmux": {"peer": "missing-marker"}}}),
                &json!({"_meta": {"acpmux": {"peer": "wrong-marker"}}}),
                &json!({"_meta": {"acpmux": {"peer": "mini"}}}),
                &json!({}),
            ]
        );
    }
}

/// Parity items 4 and 7 over the wire: the next turn's session is hinted to
/// acpmux's pool (`_acpmux/prewarm`), and a message is steered into a
/// running turn (a steered `session/prompt` with `steerOnly`).
#[test]
fn prewarm_and_steer_go_over_the_wire() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    let name = compactor_preset().name;
    assert_eq!(acpmux.prewarm("claude-sr", Some(&name), dir.path()), Ok(()));
    let text = |t: &str| vec![json!({"type": "text", "text": t})];
    assert_eq!(
        acpmux.steer("s-1", text("also this"), "optchat-steer:k:1"),
        Ok(())
    );
    assert!(
        acpmux
            .steer("s-1", text("refuse"), "optchat-steer:k:2")
            .is_err()
    );
    let requests = requests.lock().unwrap();
    let prewarm = requests
        .iter()
        .find(|r| r["method"] == "_acpmux/prewarm")
        .expect("a prewarm hint");
    assert_eq!(
        prewarm["params"],
        json!({"harness": "claude-sr", "preset": name, "cwd": dir.path()})
    );
    let steer = requests
        .iter()
        .find(|r| r["method"] == "session/prompt")
        .expect("a steer");
    assert_eq!(steer["params"]["sessionId"], "s-1");
    assert_eq!(
        steer["params"]["_meta"]["acpmux"],
        json!({"promptId": "optchat-steer:k:1", "steer": true, "steerOnly": true})
    );
}

/// Chief fast eval `acp` (eval_acp.rs): a steer sent now (the Chief's tell) carries
/// `steerNow`, so acpmux stops the agent's step for it as the pane's Send now does; a plain steer
/// (another subagent's message) does not.
#[test]
fn a_steer_sent_now_carries_steer_now_over_the_wire() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![compactor_preset()]);
    connect(&acpmux);
    let text = |t: &str| vec![json!({"type": "text", "text": t})];
    assert_eq!(
        acpmux.steer_now("s-1", text("now"), "optchat-tell:a1:1"),
        Ok(())
    );
    assert_eq!(
        acpmux.steer("s-1", text("later"), "optchat-fyi:a1:2"),
        Ok(())
    );
    let requests = requests.lock().unwrap();
    let metas: Vec<&Value> = requests
        .iter()
        .filter(|r| r["method"] == "session/prompt")
        .map(|r| &r["params"]["_meta"]["acpmux"])
        .collect();
    assert_eq!(
        metas,
        vec![
            &json!({"promptId": "optchat-tell:a1:1", "steer": true, "steerOnly": true, "steerNow": true}),
            &json!({"promptId": "optchat-fyi:a1:2", "steer": true, "steerOnly": true}),
        ]
    );
}

#[test]
fn codex_fast_uses_the_value_the_session_offers() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let requests = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        requests.clone(),
        false,
    );
    let acpmux = Acpmux::new(socket, None, vec![]);
    connect(&acpmux);
    for (harness, model) in [
        ("codex-app-server", None),
        ("codex-acp", None),
        ("codex-old", None),
        ("claude-sr", None),
        ("grok", None),
        ("codex", None),
        ("codex-sr2", None),
        ("codex", Some("gpt-6-astra")),
        ("codex-sr2", Some("gpt-6-astra")),
    ] {
        let spec = SessionSpec {
            name: format!("fast-{harness}"),
            model: model.map(str::to_owned),
            cwd: dir.path().to_owned(),
            harness: harness.into(),
            fast: true,
            policy: "deny-all".into(),
            ..Default::default()
        };
        acpmux.new_session(&spec).unwrap();
        acpmux
            .new_session(&SessionSpec {
                fast: false,
                ..spec
            })
            .unwrap();
    }
    let requests = requests.lock().unwrap();
    assert!(
        requests
            .iter()
            .any(|r| r["params"]["configId"] == "fast" && r["params"]["value"] == "true")
    );
    let speeds: Vec<_> = requests
        .iter()
        .filter(|r| {
            r["method"] == "session/set_config_option" && r["params"]["configId"] == "fast-mode"
        })
        .map(|r| r["params"]["value"].as_str().unwrap())
        .collect();
    assert_eq!(
        speeds,
        [
            "priority", "fast", "on", "on", "priority", "priority", "priority", "priority"
        ]
    );
}

#[test]
fn install_presets_skips_unchanged_presets_and_writes_only_changed() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let requests = Arc::new(Mutex::new(Vec::new()));
    let seen = requests.clone();
    let unchanged_sha = optchat_chief::audit::sha256(b"same-seed");
    std::thread::spawn(move || {
        while let Ok((stream, _)) = listener.accept() {
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut writer = stream;
            let mut line = String::new();
            while reader.read_line(&mut line).unwrap_or(0) > 0 {
                let req: Value = serde_json::from_str(&line).unwrap();
                line.clear();
                seen.lock().unwrap().push(req.clone());
                let id = req["id"].clone();
                let result = match req["method"].as_str().unwrap_or("") {
                    "initialize" => json!({"protocolVersion": 1}),
                    "_acpmux/watch" => json!({"sessions": []}),
                    "_acpmux/presets" if req["params"].get("set").is_none() => json!({
                        "presets": [
                            {
                                "name": "optchat-keep",
                                "harness": "claude-sr",
                                "error": null,
                                "description": "optchat-chief: an isolated Claude Code configuration",
                                "env": {"K": "V"},
                                "args": ["--tools", ""],
                                "systemPromptSha256": unchanged_sha,
                            },
                            {
                                "name": "optchat-change",
                                "harness": "claude-sr",
                                "error": null,
                                "description": "optchat-chief: an isolated Claude Code configuration",
                                "env": {"K": "OLD"},
                                "args": [],
                                "systemPromptSha256": null,
                            },
                        ]
                    }),
                    "_acpmux/presets" => json!({"ok": true}),
                    _ => json!({}),
                };
                let reply = json!({"jsonrpc": "2.0", "id": id, "result": result});
                let _ = writeln!(writer, "{reply}");
            }
        }
    });
    let keep = Preset {
        name: "optchat-keep".into(),
        harness: "claude-sr".into(),
        env: std::collections::BTreeMap::from([("K".into(), "V".into())]),
        args: vec!["--tools".into(), "".into()],
        system_prompt: Some("same-seed".into()),
    };
    let change = Preset {
        name: "optchat-change".into(),
        harness: "claude-sr".into(),
        env: std::collections::BTreeMap::from([("K".into(), "NEW".into())]),
        args: vec![],
        system_prompt: None,
    };
    let acpmux = Acpmux::new(socket, Some(keep), vec![change]);
    connect(&acpmux);

    assert_eq!(acpmux.preset_installed("optchat-keep"), Some(true));
    assert!(acpmux.preset_args("optchat-keep"));
    assert!(acpmux.system_prompt("optchat-keep"));
    assert_eq!(acpmux.preset_installed("optchat-change"), Some(true));

    // Identical set_system_prompt call skips writing; changed text writes once.
    assert_eq!(
        acpmux.set_system_prompt("optchat-keep", "same-seed"),
        Ok(())
    );
    assert_eq!(
        acpmux.set_system_prompt("optchat-keep", "updated-seed"),
        Ok(())
    );

    let reqs = requests.lock().unwrap();
    let preset_reqs: Vec<&Value> = reqs
        .iter()
        .filter(|r| r["method"] == "_acpmux/presets")
        .collect();
    assert_eq!(
        preset_reqs.len(),
        3,
        "1 list read + 1 changed preset write + 1 updated prompt write: {preset_reqs:?}"
    );
    assert!(preset_reqs[0]["params"].get("set").is_none());
    assert_eq!(preset_reqs[1]["params"]["name"], "optchat-change");
    assert_eq!(preset_reqs[2]["params"]["name"], "optchat-keep");
    assert_eq!(
        preset_reqs[2]["params"]["set"]["systemPrompt"],
        "updated-seed"
    );
}

#[test]
fn watch_uses_slim_fields_on_cold_start_and_follows_cursor_on_reconnect() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let listener = UnixListener::bind(&socket).unwrap();
    let requests = Arc::new(Mutex::new(Vec::new()));
    let seen = requests.clone();
    std::thread::spawn(move || {
        for conn_idx in 0..2 {
            let Ok((stream, _)) = listener.accept() else {
                break;
            };
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut writer = stream;
            let mut line = String::new();
            while reader.read_line(&mut line).unwrap_or(0) > 0 {
                let req: Value = serde_json::from_str(&line).unwrap();
                line.clear();
                seen.lock().unwrap().push(req.clone());
                let id = req["id"].clone();
                let method = req["method"].as_str().unwrap_or("");
                let result = match method {
                    "initialize" => json!({
                        "protocolVersion": 1,
                        "_meta": {"acpmux": {"capabilities": ["session-list-filters-v1", "session-list-follow-v1"]}}
                    }),
                    "_acpmux/watch" if conn_idx == 0 => json!({
                        "sessions": [{"sessionId": "s-1", "name": "one", "status": "idle"}],
                        "nextCursor": "c1",
                        "listEpoch": "ep-1",
                        "listSeq": 10
                    }),
                    "_acpmux/sessions" => json!({
                        "sessions": [{"sessionId": "s-2", "name": "two", "status": "idle"}]
                    }),
                    "_acpmux/watch" => json!({
                        "follow": true,
                        "sessions": [{"sessionId": "s-3", "name": "three", "status": "running"}],
                        "gone": [{"sessionId": "s-1"}],
                        "listEpoch": "ep-1",
                        "listSeq": 12,
                        "more": false
                    }),
                    _ => json!({}),
                };
                let reply = json!({"jsonrpc": "2.0", "id": id, "result": result});
                let _ = writeln!(writer, "{reply}");
                if conn_idx == 0 && method == "_acpmux/sessions" {
                    // Drop the first connection after the initial list completes so Acpmux reconnects.
                    break;
                }
            }
        }
    });

    let acpmux = Acpmux::joining(socket);
    let (up_tx, up_rx) = std::sync::mpsc::channel();
    acpmux.spawn_link(
        Arc::new(move |ev| {
            if let AgentEvent::Up(list) = ev {
                let _ = up_tx.send(list);
            }
        }),
        Arc::new(|_| {}),
    );
    let first = up_rx
        .recv_timeout(std::time::Duration::from_secs(5))
        .expect("first connect");
    let mut first_ids: Vec<_> = first.iter().map(|s| s.session_id.as_str()).collect();
    first_ids.sort();
    assert_eq!(first_ids, ["s-1", "s-2"]);

    let second = up_rx
        .recv_timeout(std::time::Duration::from_secs(5))
        .expect("reconnect follow");
    let mut second_ids: Vec<_> = second.iter().map(|s| s.session_id.as_str()).collect();
    second_ids.sort();
    assert_eq!(second_ids, ["s-2", "s-3"]);

    let reqs = requests.lock().unwrap();
    let watches: Vec<&Value> = reqs
        .iter()
        .filter(|r| r["method"] == "_acpmux/watch")
        .collect();
    let pages: Vec<&Value> = reqs
        .iter()
        .filter(|r| r["method"] == "_acpmux/sessions")
        .collect();
    assert_eq!(watches.len(), 2);
    assert!(
        watches[0]["params"]["fields"].is_array(),
        "cold watch projects fields"
    );
    assert_eq!(
        pages.len(),
        1,
        "reconnect follow must not call _acpmux/sessions"
    );
    assert!(
        pages[0]["params"]["fields"].is_array(),
        "cold page projects fields"
    );
    assert_eq!(watches[1]["params"]["afterSeq"], 10);
    assert_eq!(watches[1]["params"]["listEpoch"], "ep-1");
}
