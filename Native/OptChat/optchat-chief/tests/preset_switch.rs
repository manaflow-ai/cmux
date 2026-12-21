//! An engine switch reuses the acpmux daemon of the Chief home, which saved
//! the presets of the last host (acpmux merges a `set` into the saved
//! preset). A Claude preset leaves `args` and `systemPrompt` behind, and a
//! codex host's set that does not clear them was refused: "args: only Claude
//! Code harnesses take preset args", so every compactor session failed to
//! start (cmux-lawrence-2 preflight, 2026-10-06).

use crate::common;

use std::collections::BTreeMap;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex};

use optchat_chief::acpmux::{Acpmux, AgentEvent, AgentPort, Preset, SessionSpec};
use serde_json::{Value, json};

/// A fake acpmux that keeps presets and merges each `set` into the saved
/// one as acpmux does: a key that is absent keeps its saved value, `null`
/// clears it; preset args and system prompts on a non-Claude harness are
/// refused on both `_acpmux/presets`, `session/new`, and `_acpmux/prewarm`.
fn serve(
    listener: UnixListener,
    saved: Arc<Mutex<BTreeMap<String, Value>>>,
    sets: Arc<Mutex<Vec<Value>>>,
) {
    serve_recording(listener, saved, sets, Arc::new(Mutex::new(Vec::new())));
}

fn serve_recording(
    listener: UnixListener,
    saved: Arc<Mutex<BTreeMap<String, Value>>>,
    sets: Arc<Mutex<Vec<Value>>>,
    calls: Arc<Mutex<Vec<Value>>>,
) {
    let check_preset = |saved: &BTreeMap<String, Value>, harness: &str, preset: Option<&str>| {
        let Some(name) = preset else { return Ok(()) };
        let Some(p) = saved.get(name) else {
            return Err(format!("unknown preset {name:?}"));
        };
        let claude = harness.starts_with("claude");
        let args = p
            .get("args")
            .and_then(Value::as_array)
            .is_some_and(|a| !a.is_empty());
        let prompt = p.get("systemPrompt").is_some();
        if !claude && args {
            return Err(
                "args: only Claude Code harnesses take preset args; this harness takes none"
                    .to_owned(),
            );
        }
        if !claude && prompt {
            return Err(format!(
                "preset {name:?} has a system prompt, which only Claude Code harnesses take"
            ));
        }
        Ok(())
    };
    std::thread::spawn(move || {
        for conn in listener.incoming().flatten() {
            let saved = saved.clone();
            let sets = sets.clone();
            let calls = calls.clone();
            std::thread::spawn(move || {
                let mut out = conn.try_clone().unwrap();
                for line in BufReader::new(conn).lines() {
                    let Ok(line) = line else { return };
                    let req: Value = serde_json::from_str(&line).unwrap();
                    let id = req["id"].clone();
                    let method = req["method"].as_str().unwrap_or("");
                    let reply = match method {
                        "_acpmux/sessions" => {
                            json!({"jsonrpc": "2.0", "id": id, "result": {"sessions": []}})
                        }
                        "session/new" => {
                            calls.lock().unwrap().push(req.clone());
                            let meta = req.pointer("/params/_meta/acpmux");
                            let harness = meta
                                .and_then(|m| m.get("harness"))
                                .and_then(Value::as_str)
                                .unwrap_or("");
                            let preset_name =
                                meta.and_then(|m| m.get("preset")).and_then(Value::as_str);
                            let map = saved.lock().unwrap();
                            match check_preset(&map, harness, preset_name) {
                                Ok(()) => {
                                    json!({"jsonrpc": "2.0", "id": id, "result": {"sessionId": "s-1"}})
                                }
                                Err(msg) => {
                                    json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": msg}})
                                }
                            }
                        }
                        "_acpmux/prewarm" => {
                            calls.lock().unwrap().push(req.clone());
                            let harness = req
                                .pointer("/params/harness")
                                .and_then(Value::as_str)
                                .unwrap_or("");
                            let preset_name = req.pointer("/params/preset").and_then(Value::as_str);
                            let map = saved.lock().unwrap();
                            match check_preset(&map, harness, preset_name) {
                                Ok(()) => json!({"jsonrpc": "2.0", "id": id, "result": {}}),
                                Err(msg) => {
                                    json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": msg}})
                                }
                            }
                        }
                        "_acpmux/presets" if req["params"].get("set").is_some() => {
                            sets.lock().unwrap().push(req["params"].clone());
                            let name = req["params"]["name"].as_str().unwrap().to_owned();
                            let mut map = saved.lock().unwrap();
                            let mut merged = map.get(&name).cloned().unwrap_or_else(|| json!({}));
                            for (k, v) in req["params"]["set"].as_object().unwrap() {
                                if v.is_null() {
                                    merged.as_object_mut().unwrap().remove(k);
                                } else {
                                    merged[k] = v.clone();
                                }
                            }
                            let claude = merged["harness"]
                                .as_str()
                                .is_some_and(|h| h.starts_with("claude"));
                            let args = merged
                                .get("args")
                                .and_then(Value::as_array)
                                .is_some_and(|a| !a.is_empty());
                            let prompt = merged.get("systemPrompt").is_some();
                            if !claude && args {
                                json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": "args: only Claude Code harnesses take preset args; this harness takes none"}})
                            } else if !claude && prompt {
                                json!({"jsonrpc": "2.0", "id": id, "error": {"code": -32602, "message": "systemPrompt: only Claude Code harnesses take a system prompt file"}})
                            } else {
                                map.insert(name, merged);
                                json!({"jsonrpc": "2.0", "id": id, "result": {}})
                            }
                        }
                        _ => json!({"jsonrpc": "2.0", "id": id, "result": {}}),
                    };
                    writeln!(out, "{reply}").unwrap();
                }
            });
        }
    });
}

fn connect(acpmux: &Arc<Acpmux>) {
    let (tx, rx) = channel();
    let sink = Mutex::new(tx);
    acpmux.spawn_link(
        Arc::new(move |e| {
            let _ = sink.lock().unwrap().send(e);
        }),
        Arc::new(|_: &str| {}),
    );
    loop {
        if matches!(rx.recv_timeout(common::WAIT).unwrap(), AgentEvent::Up(_)) {
            return;
        }
    }
}

fn preset(harness: &str, args: Vec<String>, prompt: Option<&str>) -> Preset {
    Preset {
        name: "optchat-compact-1a2b3c4d-slot-0".into(),
        harness: harness.into(),
        env: BTreeMap::new(),
        args,
        system_prompt: prompt.map(str::to_owned),
    }
}

#[test]
fn a_codex_host_installs_the_compactor_preset_a_claude_host_saved() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let saved = Arc::new(Mutex::new(BTreeMap::new()));
    let sets = Arc::new(Mutex::new(Vec::new()));
    serve(
        UnixListener::bind(&socket).unwrap(),
        saved.clone(),
        sets.clone(),
    );
    // The claude-sr host before the switch.
    let claude = Acpmux::new(
        socket.clone(),
        None,
        vec![preset(
            "claude-sr",
            vec!["--tools".into(), String::new()],
            Some("seed"),
        )],
    );
    connect(&claude);
    // The codex host after it, on the same daemon.
    let codex = Acpmux::new(socket, None, vec![preset("codex", Vec::new(), None)]);
    connect(&codex);
    let spec = SessionSpec {
        name: "optchat-compact-1a2b3c4d-0-0".into(),
        cwd: dir.path().to_owned(),
        harness: "codex".into(),
        policy: "deny-all".into(),
        model: None,
        effort: None,
        preset: Some("optchat-compact-1a2b3c4d-slot-0".into()),
        tags: Default::default(),
        env: Default::default(),
        fast: false,
        peer: None,
        stop_condition: None,
    };
    let started = codex.new_session(&spec);
    assert_eq!(
        started,
        Ok("s-1".into()),
        "the compactor session starts on codex"
    );
    let saved = saved.lock().unwrap();
    let kept = &saved["optchat-compact-1a2b3c4d-slot-0"];
    assert_eq!(kept["harness"], "codex");
    assert!(
        kept.get("args").is_none() && kept.get("systemPrompt").is_none(),
        "{kept}"
    );
}

/// Regression test for Chief failing on non-Claude harnesses with:
/// `session/new: args: only Claude Code harnesses take preset args; this harness takes none`.
///
/// When a Claude-default port has its Claude turn preset (with `--setting-sources`,
/// `--tools`, and `systemPrompt`), a `session/new` or `_acpmux/prewarm` on a non-Claude
/// harness with `preset: None` must never fall back to the Claude preset.
#[test]
fn a_claude_port_never_falls_back_to_its_claude_preset_for_other_harnesses() {
    let dir = tempfile::tempdir().unwrap();
    let socket = dir.path().join("acpmux.sock");
    let saved = Arc::new(Mutex::new(BTreeMap::new()));
    let sets = Arc::new(Mutex::new(Vec::new()));
    let calls = Arc::new(Mutex::new(Vec::new()));
    serve_recording(
        UnixListener::bind(&socket).unwrap(),
        saved.clone(),
        sets.clone(),
        calls.clone(),
    );
    let claude_turn = Preset {
        name: "optchat-chief-1a2b3c4d".into(),
        harness: "claude".into(),
        env: BTreeMap::new(),
        args: optchat_chief::host::turn_isolation_args(),
        system_prompt: Some("chief system prompt".into()),
    };
    let port = Acpmux::new(socket, Some(claude_turn), Vec::new());
    connect(&port);

    // Every non-Claude harness must start and prewarm without inheriting the Claude preset.
    for harness in ["gemini", "codex", "opencode", "antigravity", "pi", "unii"] {
        let spec = SessionSpec {
            name: format!("optchat-1a2b3c4d-{harness}"),
            cwd: dir.path().to_owned(),
            harness: harness.into(),
            policy: "approve-all".into(),
            model: None,
            effort: None,
            preset: None,
            tags: Default::default(),
            env: Default::default(),
            fast: false,
            peer: None,
            stop_condition: None,
        };
        assert_eq!(
            port.new_session(&spec),
            Ok("s-1".into()),
            "{harness} session/new must not fall back to the Claude preset"
        );
        assert_eq!(
            port.prewarm(harness, None, dir.path()),
            Ok(()),
            "{harness} prewarm must not fall back to the Claude preset"
        );
    }

    // Claude harnesses still inherit the Claude turn preset when `preset` is None.
    for harness in ["claude", "claude-sr"] {
        let spec = SessionSpec {
            name: format!("optchat-1a2b3c4d-{harness}"),
            cwd: dir.path().to_owned(),
            harness: harness.into(),
            policy: "approve-all".into(),
            model: None,
            effort: None,
            preset: None,
            tags: Default::default(),
            env: Default::default(),
            fast: false,
            peer: None,
            stop_condition: None,
        };
        assert_eq!(port.new_session(&spec), Ok("s-1".into()), "{harness}");
        assert_eq!(port.prewarm(harness, None, dir.path()), Ok(()), "{harness}");
    }

    let calls = calls.lock().unwrap();
    for call in calls.iter() {
        let method = call["method"].as_str().unwrap_or("");
        let (harness, preset) = if method == "session/new" {
            (
                call.pointer("/params/_meta/acpmux/harness")
                    .and_then(Value::as_str)
                    .unwrap_or(""),
                call.pointer("/params/_meta/acpmux/preset")
                    .and_then(Value::as_str),
            )
        } else {
            (
                call.pointer("/params/harness")
                    .and_then(Value::as_str)
                    .unwrap_or(""),
                call.pointer("/params/preset").and_then(Value::as_str),
            )
        };
        if harness.starts_with("claude") {
            assert_eq!(
                preset,
                Some("optchat-chief-1a2b3c4d"),
                "{method} on {harness}: {call}"
            );
        } else {
            assert_eq!(preset, None, "{method} on {harness}: {call}");
        }
    }
}

/// Switching a Claude-default Chief to Gemini, OpenCode, Codex, and back must
/// select each family's own turn preset and must never leak Claude's default
/// model (`OPTCHAT_CHIEF_MODEL`) or effort (`medium` / `max`) onto non-Claude
/// harnesses.
#[test]
fn a_claude_brain_switches_cleanly_to_gemini_opencode_codex_and_back() {
    use optchat_chief::acpmux::Family;
    use optchat_chief::brain::{EngineRequest, Input, ReactionFields, Settings};

    let dir = tempfile::tempdir().unwrap();
    let engine_file = dir.path().join("engine.json");
    let families = BTreeMap::from([
        ("claude".to_owned(), Family::Claude),
        ("codex".to_owned(), Family::Codex),
        ("gemini".to_owned(), Family::Other),
        ("opencode".to_owned(), Family::Other),
        ("antigravity".to_owned(), Family::Other),
    ]);
    let s = Settings {
        harness: "claude".into(),
        model: Some("claude-opus-5-5".into()),
        effort: Some("max".into()),
        turn_preset: Some("optchat-chief-1a2b3c4d".into()),
        codex_preset: Some("optchat-chief-codex-1a2b3c4d".into()),
        other_preset: Some("optchat-chief-other-1a2b3c4d".into()),
        engine_file: Some(engine_file.clone()),
        families,
        ..common::settings(dir.path())
    };
    let owner = Arc::new(Mutex::new(common::Owner {
        summary: Some(common::summary()),
        ..common::Owner::default()
    }));
    let mut h = common::Harness::configured(
        dir,
        common::default_script(),
        owner,
        s,
        Arc::new(|_: &str| {}),
    );
    {
        let mut inner = h.agents.inner.lock().unwrap();
        inner.system_prompts = true;
        inner.catalog = Some(json!({"harnesses": {
            "claude": {"kind": "claude-stdio", "argv": ["/usr/bin/claude"], "family": "claude"},
            "codex": {"kind": "acp", "argv": ["/usr/bin/codex"], "family": "codex"},
            "gemini": {"kind": "acp", "argv": ["/usr/bin/gemini"], "family": "gemini"},
            "opencode": {"kind": "acp", "argv": ["/usr/bin/opencode"], "family": "opencode"},
            "antigravity": {"kind": "acp", "argv": ["/usr/bin/agy"], "family": "antigravity"},
        }, "defaultHarness": "claude"}));
    }
    h.connect();

    let set_harness = |h: &mut common::Harness, harness: &str| -> Value {
        let (reply, answer) = channel();
        h.brain.step(Input::Engine {
            request: EngineRequest::Set {
                harness: Some(harness.to_owned()),
                model: Some("default".to_owned()),
                effort: Some("default".to_owned()),
                speed: Some("default".to_owned()),
                compactor_speed: None,
                compactor_harness: None,
                compactor_model: None,
                turn_routing: None,
                reactions: Box::new(ReactionFields::default()),
            },
            reply,
        });
        answer.recv_timeout(common::WAIT).unwrap()
    };

    // 1. Switch to Gemini: uses `optchat-chief-other-*`, clears Claude's model and effort.
    let ans = set_harness(&mut h, "gemini");
    assert_eq!(ans["engine"]["harness"], "gemini", "{ans}");
    assert!(ans["engine"]["model"].is_null(), "{ans}");
    assert!(ans["engine"]["effort"].is_null(), "{ans}");
    h.say("user_local", "hi gemini");
    h.settle_posts();
    {
        let inner = h.agents.inner.lock().unwrap();
        let spec = inner.specs.last().expect("gemini turn spec");
        assert_eq!(spec.harness, "gemini");
        assert_eq!(spec.preset.as_deref(), Some("optchat-chief-other-1a2b3c4d"));
        assert_eq!(spec.model, None);
        assert_eq!(spec.effort, None);
        let prewarm = inner.prewarms.last().expect("gemini prewarm");
        assert_eq!(prewarm.0, "gemini");
        assert_eq!(prewarm.1.as_deref(), Some("optchat-chief-other-1a2b3c4d"));
    }

    // 2. Switch to OpenCode: shares the generic `optchat-chief-other-*` turn preset.
    let ans = set_harness(&mut h, "opencode");
    assert_eq!(ans["engine"]["harness"], "opencode", "{ans}");
    assert!(ans["engine"]["model"].is_null(), "{ans}");
    assert!(ans["engine"]["effort"].is_null(), "{ans}");
    h.say("user_local", "hi opencode");
    h.settle_posts();
    {
        let inner = h.agents.inner.lock().unwrap();
        let spec = inner.specs.last().expect("opencode turn spec");
        assert_eq!(spec.harness, "opencode");
        assert_eq!(spec.preset.as_deref(), Some("optchat-chief-other-1a2b3c4d"));
        assert_eq!(spec.model, None);
        assert_eq!(spec.effort, None);
    }

    // 3. Switch to Codex: uses `optchat-chief-codex-*`, Codex's default `medium` effort
    // (never Claude's `max`), and never Claude's `claude-opus-5-5` model.
    let ans = set_harness(&mut h, "codex");
    assert_eq!(ans["engine"]["harness"], "codex", "{ans}");
    assert!(ans["engine"]["model"].is_null(), "{ans}");
    assert_eq!(ans["engine"]["effort"], "medium", "{ans}");
    h.say("user_local", "hi codex");
    h.settle_posts();
    {
        let inner = h.agents.inner.lock().unwrap();
        let spec = inner.specs.last().expect("codex turn spec");
        assert_eq!(spec.harness, "codex");
        assert_eq!(spec.preset.as_deref(), Some("optchat-chief-codex-1a2b3c4d"));
        assert_eq!(spec.model, None);
        assert_eq!(spec.effort.as_deref(), Some("medium"));
    }

    // 4. Switch back to Claude: restores Claude's preset, model, and effort.
    let ans = set_harness(&mut h, "claude");
    assert_eq!(ans["engine"]["harness"], "claude", "{ans}");
    assert_eq!(ans["engine"]["model"], "claude-opus-5-5", "{ans}");
    assert_eq!(ans["engine"]["effort"], "max", "{ans}");
    h.say("user_local", "back to claude");
    h.settle_posts();
    {
        let inner = h.agents.inner.lock().unwrap();
        let spec = inner.specs.last().expect("claude turn spec");
        assert_eq!(spec.harness, "claude");
        assert_eq!(spec.preset.as_deref(), Some("optchat-chief-1a2b3c4d"));
        assert_eq!(spec.model.as_deref(), Some("claude-opus-5-5"));
        assert_eq!(spec.effort.as_deref(), Some("max"));
    }

    // 5. Unknown harness in engine.json falls back cleanly without leaking its model/effort.
    std::fs::write(
        &engine_file,
        r#"{"harness":"removed-acp","model":"removed-model","effort":"low"}"#,
    )
    .unwrap();
    h.say("user_local", "unknown fallback");
    h.settle_posts();
    {
        let inner = h.agents.inner.lock().unwrap();
        let spec = inner.specs.last().expect("fallback turn spec");
        assert_eq!(spec.harness, "claude");
        assert_eq!(spec.model.as_deref(), Some("claude-opus-5-5"));
        assert_eq!(spec.effort.as_deref(), Some("max"));
    }
}

/// Subagents spawned from a non-Claude turn (e.g. Gemini) use the `-other`
/// subagent preset and drop Claude's default `medium` effort.
#[test]
fn a_gemini_turn_spawns_subagents_with_other_preset_and_no_claude_effort() {
    use optchat_chief::acpmux::Family;
    use optchat_chief::brain::Settings;
    use optchat_chief::subagents::{Spawner, SubagentSettings, family_preset};
    use optchat_chief::tools::Orchestrator;

    assert_eq!(
        family_preset("optchat-sub-h0me", Family::Other).as_deref(),
        Some("optchat-sub-h0me-other")
    );

    let dir = tempfile::tempdir().unwrap();
    let engine_file = dir.path().join("engine.json");
    std::fs::write(&engine_file, r#"{"harness":"gemini"}"#).unwrap();
    let s = Settings {
        harness: "claude".into(),
        model: Some("claude-opus-5-5".into()),
        effort: Some("medium".into()),
        turn_preset: Some("optchat-chief-h0me".into()),
        other_preset: Some("optchat-chief-other-h0me".into()),
        engine_file: Some(engine_file.clone()),
        families: BTreeMap::from([
            ("claude".to_owned(), Family::Claude),
            ("gemini".to_owned(), Family::Other),
        ]),
        ..common::settings(dir.path())
    };
    let owner = Arc::new(Mutex::new(common::Owner {
        summary: Some(common::summary()),
        ..common::Owner::default()
    }));
    let mut h = common::Harness::configured(
        dir,
        common::default_script(),
        owner,
        s,
        Arc::new(|_: &str| {}),
    );
    h.agents.inner.lock().unwrap().catalog = Some(json!({"harnesses": {
        "claude": {"kind": "claude-stdio", "argv": ["/usr/bin/claude"], "family": "claude"},
        "gemini": {"kind": "acp", "argv": ["/usr/bin/gemini"], "family": "gemini"},
    }, "defaultHarness": "claude"}));
    h.connect();
    h.say("user_local", "start on gemini");
    h.settle_posts();

    let spawner = Arc::new(
        Spawner::new(
            h.chat.clone(),
            h.agents.clone(),
            SubagentSettings {
                harness: "claude".into(),
                policy: "approve-all".into(),
                model: None,
                effort: Some("medium".into()),
                preset: Some("optchat-sub-h0me".into()),
                cwd: h.dir.path().join("subagent"),
                prefix: "optchat-sub-h0me".into(),
                parent: optchat_chief::brain::PARENT.into(),
                claude_md: Some("claude subagent text".into()),
            },
            h.tx.clone(),
            Arc::new(|_: &str| {}),
        )
        .with_engine_file(Some(engine_file))
        .with_families(BTreeMap::from([
            ("claude".to_owned(), Family::Claude),
            ("gemini".to_owned(), Family::Other),
        ])),
    );
    let sp = spawner.clone();
    let handle = std::thread::spawn(move || sp.spawn(vec!["check the docs".into()], None));
    while !handle.is_finished() {
        if let Ok(input) = h.rx.recv_timeout(std::time::Duration::from_millis(20)) {
            h.brain.step(input);
        }
    }
    let answer = handle.join().unwrap().unwrap();
    assert!(answer.contains("Started a1"), "{answer}");

    let inner = h.agents.inner.lock().unwrap();
    let sub = inner
        .specs
        .iter()
        .find(|spec| spec.name.starts_with("optchat-sub-h0me-"))
        .expect("subagent spec");
    assert_eq!(sub.harness, "gemini");
    assert_eq!(sub.preset.as_deref(), Some("optchat-sub-h0me-other"));
    assert_eq!(sub.model, None);
    assert_eq!(sub.effort, None);
}
