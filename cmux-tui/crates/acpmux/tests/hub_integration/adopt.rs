use super::*;
use acpmux::adopt::HarnessHomes;

/// A new agent session id for one test, so tests running at once (in this
/// run, in another binary, or in another checkout's run on the same builder)
/// never share a chat or its holder.
fn session_id() -> String {
    uuid::Uuid::now_v7().to_string()
}

/// A hub whose fake harnesses are Codex-family, and a fixture Codex store
/// holding one rollout recorded in a temp project folder.
/// Returns the hub, a client, the temp root, the project folder and the
/// recorded session's id.
async fn adopt_setup() -> (Arc<Hub>, TestClient, std::path::PathBuf, std::path::PathBuf, String) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let profile = |env: &[(&str, &str)]| HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env: env.iter().map(|(k, v)| ((*k).to_owned(), (*v).to_owned())).collect(),
        description: None,
        fallback: None,
        family: Some("codex".into()),
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut agents = BTreeMap::new();
    agents.insert("fakecodex".to_owned(), profile(&[]));
    agents.insert("noload".to_owned(), profile(&[("FAKE_NO_LOAD", "1")]));
    // codex-acp's answer while another Codex (classic cmux's terminal) holds the thread.
    agents.insert(
        "heldcodex".to_owned(),
        profile(&[("FAKE_LOAD_ERROR", "thread 0199 already has an active writer")]),
    );
    let mut cfg = Config {
        harnesses: agents,
        default_harness: Some("fakecodex".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);

    let root =
        std::path::PathBuf::from("/tmp").join(format!("acpmux-adopt-hub-{}", uuid::Uuid::now_v7()));
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let id = session_id();
    let rollout =
        root.join(format!("codex/sessions/2026/10/02/rollout-2026-10-02T09-00-00-{id}.jsonl"));
    std::fs::create_dir_all(rollout.parent().unwrap()).unwrap();
    let record = json!({"type": "session_meta", "payload": {"id": id, "cwd": project}});
    std::fs::write(&rollout, format!("{record}\n")).unwrap();
    hub.set_harness_homes(HarnessHomes {
        claude: root.join("claude"),
        codex: root.join("codex"),
        antigravity: root.join("antigravity"),
        antigravity_desktop: root.join("antigravity-desktop"),
    });

    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut client = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    client
        .request(method::INITIALIZE, json!({"protocolVersion": 1, "clientInfo": {"name": "test"}}))
        .await
        .unwrap();
    (hub, client, root, project, id)
}

fn adopt(harness: &str, id: &str) -> Value {
    adopt_if_live(harness, id, None)
}

/// `adopt` with `ifLive` (`refuse`, `fork` or `open`) when given.
fn adopt_if_live(harness: &str, id: &str, if_live: Option<&str>) -> Value {
    let mut request = json!({"agentSessionId": id});
    if let Some(if_live) = if_live {
        request["ifLive"] = json!(if_live);
    }
    let acpmux = json!({"harness": harness, "adopt": request});
    json!({"mcpServers": [], "_meta": {"acpmux": acpmux}})
}

/// A running process named like a harness (`python3 <dir>/<name>`, a script
/// that sleeps) in `cwd`, which holds no chat: another harness in the chat's
/// folder does not make the chat live. A copied `sleep` would not do: a
/// multicall coreutils exits on an unknown argv[0].
fn harness_stand_in(
    dir: &std::path::Path,
    name: &str,
    cwd: &std::path::Path,
) -> std::process::Child {
    let script = dir.join(name);
    std::fs::create_dir_all(dir).unwrap();
    std::fs::write(&script, "import time\ntime.sleep(60)\n").unwrap();
    std::process::Command::new("python3").arg(&script).current_dir(cwd).spawn().unwrap()
}

#[tokio::test]
async fn adopt_loads_the_harness_session_in_its_recorded_cwd() {
    let (hub, mut c, root, project, chat) = adopt_setup().await;
    let s = c.request(method::SESSION_NEW, adopt("fakecodex", &chat)).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let meta = session.meta();
    assert_eq!(meta.agent_session_id.as_deref(), Some(chat.as_str()));
    assert_eq!(meta.cwd, project);
    let events = hub.events(&session.id, 0, 10_000).unwrap();
    let mux = |kind: &str| {
        events.iter().find(|e| e.dir == "mux" && e.kind == kind).map(|e| e.msg.clone())
    };
    assert_eq!(mux("adopted"), Some(json!({"agentSessionId": chat})));
    assert_eq!(mux("resumed"), Some(json!({"level": "exact"})));
    assert!(events.iter().any(|e| e.dir == "out" && e.kind == "session/load"));
    assert!(!events.iter().any(|e| e.dir == "out" && e.kind == "session/new"));

    // Adopting the same id again, from any profile of the family, is the same session.
    let again = c.request(method::SESSION_NEW, adopt("noload", &chat)).await.unwrap();
    assert_eq!(again["sessionId"], id.as_str());
    assert_eq!(hub.sessions().len(), 1);
    let _ = std::fs::remove_dir_all(root);
}

/// Fails closed: an id the store lacks, a path-shaped id, and an agent that
/// cannot load the session are errors, and no session is left behind.
#[tokio::test]
async fn adopt_refuses_unknown_ids_and_agents_that_cannot_resume() {
    let (hub, mut c, root, _, chat) = adopt_setup().await;
    let missing = "0199a1b2-0000-7000-8000-000000000000";
    let unknown = c.request(method::SESSION_NEW, adopt("fakecodex", missing)).await;
    assert!(unknown.unwrap_err().contains("no codex session"));
    let path = c.request(method::SESSION_NEW, adopt("fakecodex", "../../etc/passwd")).await;
    assert!(path.unwrap_err().contains("not a session id"));
    let no_load = c.request(method::SESSION_NEW, adopt("noload", &chat)).await;
    assert!(no_load.unwrap_err().contains("could not resume"));
    assert!(hub.sessions().is_empty());
    let _ = std::fs::remove_dir_all(root);
}

/// A Codex chat another Codex still writes, though nothing showed it live
/// (classic cmux's terminal runs a bare `codex`, idle for minutes), says where
/// it is open and what to do, not that the agent "could not resume" it (cx-l7g6k).
#[tokio::test]
async fn adopt_of_a_chat_another_codex_holds_says_to_quit_it_there() {
    let (hub, mut c, root, _, chat) = adopt_setup().await;
    let held = c.request(method::SESSION_NEW, adopt("heldcodex", &chat)).await.unwrap_err();
    assert!(held.contains("is still open in another app"), "{held}");
    assert!(held.contains("quit it there, then open it again"), "{held}");
    assert!(hub.sessions().is_empty());
    let _ = std::fs::remove_dir_all(root);
}

/// A chat still open in another process (a terminal running `codex resume
/// <id>`, which holds the thread's writer lock) is not adopted silently: two
/// harnesses resuming one conversation fork it. `ifLive: "open"` adopts it
/// anyway; only Claude Code chats fork on adopt.
#[tokio::test]
async fn adopt_refuses_a_chat_live_in_another_process() {
    let (hub, mut c, root, project, _) = adopt_setup().await;
    let live = session_id();
    let rollout =
        root.join(format!("codex/sessions/2026/10/02/rollout-2026-10-02T10-00-00-{live}.jsonl"));
    let record = json!({"type": "session_meta", "payload": {"id": live, "cwd": project}});
    std::fs::write(&rollout, format!("{record}\n")).unwrap();
    let lock = root.join(format!("codex/thread-writer-locks/{live}.lock"));
    std::fs::create_dir_all(lock.parent().unwrap()).unwrap();
    let mut other = writer_lock_holder(&lock);
    let refused = c.request(method::SESSION_NEW, adopt("fakecodex", &live)).await.unwrap_err();
    assert!(refused.contains("open in another process"), "{refused}");
    let fork =
        c.request(method::SESSION_NEW, adopt_if_live("fakecodex", &live, Some("fork"))).await;
    assert!(fork.unwrap_err().contains("only Claude Code chats fork"));
    assert!(hub.sessions().is_empty());

    let opened =
        c.request(method::SESSION_NEW, adopt_if_live("fakecodex", &live, Some("open"))).await;
    let id = opened.unwrap()["sessionId"].as_str().unwrap().to_owned();
    assert_eq!(hub.resolve(&id).unwrap().meta().agent_session_id.as_deref(), Some(live.as_str()));
    let _ = other.kill();
    let _ = other.wait();
    let _ = std::fs::remove_dir_all(root);
}

/// `ifLive: "fork"` on a Claude Code chat starts a new chat from it
/// (`claude --resume <id> --fork-session`), leaving the live one alone.
#[tokio::test]
async fn adopt_forks_a_live_claude_chat_when_asked() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fakeclaude": {"argv": ["python3", fake], "kind": "claude-stdio"}},
        "defaultHarness": "fakeclaude",
        "permissionPolicy": "approve-all",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let root = std::path::PathBuf::from("/tmp")
        .join(format!("acpmux-adopt-fork-{}", uuid::Uuid::now_v7()));
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let fork_id = session_id();
    let transcript = root.join(format!("claude/projects/-project/{fork_id}.jsonl"));
    std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
    std::fs::write(&transcript, format!("{}\n", json!({"type": "user", "cwd": project}))).unwrap();
    hub.set_harness_homes(HarnessHomes {
        claude: root.join("claude"),
        codex: root.join("codex"),
        antigravity: root.join("antigravity"),
        antigravity_desktop: root.join("antigravity-desktop"),
    });
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut c = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    c.request(method::INITIALIZE, json!({"protocolVersion": 1, "clientInfo": {"name": "test"}}))
        .await
        .unwrap();

    // A running Claude Code registered it: live.
    let mut harness = harness_stand_in(&root.join("bin"), "claude", &project);
    std::thread::sleep(Duration::from_millis(50));
    let started_at =
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis();
    let entry = json!({"pid": harness.id(), "sessionId": fork_id, "startedAt": started_at});
    std::fs::create_dir_all(root.join("claude/sessions")).unwrap();
    std::fs::write(root.join(format!("claude/sessions/{}.json", harness.id())), entry.to_string())
        .unwrap();
    let refused = c.request(method::SESSION_NEW, adopt("fakeclaude", &fork_id)).await.unwrap_err();
    assert!(refused.contains("open in another process"), "{refused}");
    let forked =
        c.request(method::SESSION_NEW, adopt_if_live("fakeclaude", &fork_id, Some("fork"))).await;
    let id = forked.unwrap()["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(session.meta().cwd, project);
    assert_ne!(session.meta().agent_session_id.as_deref(), Some(fork_id.as_str()));
    let events = hub.events(&session.id, 0, 10_000).unwrap();
    let mux = |kind: &str| {
        events.iter().find(|e| e.dir == "mux" && e.kind == kind).map(|e| e.msg.clone())
    };
    assert_eq!(mux("adopted"), Some(json!({"agentSessionId": fork_id, "fork": true})));
    assert_eq!(mux("resumed"), Some(json!({"level": "fork"})));
    let _ = harness.kill();
    let _ = harness.wait();
    let _ = std::fs::remove_dir_all(root);
}

/// The replayed history of an adopted chat: its records from the first `turn_started` through
/// the last `turn_result`. A Claude Code chat's start records (`resumed`) follow them, as its
/// past is replayed before its harness starts.
fn replayed(hub: &Hub, id: &str) -> Vec<acpmux::store::EventRecord> {
    let events = hub.events(id, 0, 10_000).unwrap();
    let start = events.iter().position(|e| e.kind == "turn_started").expect("a replayed turn");
    let end = events.iter().rposition(|e| e.kind == "turn_result").expect("a replayed turn's end");
    events[start..=end].to_vec()
}

/// The session update of an `in` record.
fn update_of(e: &acpmux::store::EventRecord) -> &Value {
    e.msg.pointer("/params/update").unwrap_or(&Value::Null)
}

/// `value` without the canonical paths the hub records beside a tool call's
/// (`_meta.acpmux.canonicalPath`, hub/tool_paths.rs), and without a `_meta`
/// that held only that: the paths as the agent wrote them.
fn as_written(value: &Value) -> Value {
    match value {
        Value::Array(items) => Value::Array(items.iter().map(as_written).collect()),
        Value::Object(fields) => {
            let mut out = serde_json::Map::new();
            for (key, field) in fields {
                let field = as_written(field);
                if key == "_meta" {
                    let mut meta = field.clone();
                    if let Some(acpmux) = meta.get_mut("acpmux").and_then(Value::as_object_mut) {
                        acpmux.remove("canonicalPath");
                        if acpmux.is_empty() {
                            meta.as_object_mut().unwrap().remove("acpmux");
                        }
                    }
                    if meta.as_object().is_some_and(|m| m.is_empty()) {
                        continue;
                    }
                    out.insert(key.clone(), meta);
                } else {
                    out.insert(key.clone(), field);
                }
            }
            Value::Object(out)
        }
        other => other.clone(),
    }
}

/// The canonical form of `path` the hub records for a file in a folder that
/// exists: the folder's real path (/tmp is /private/tmp on macOS).
fn canonical_in(path: &str) -> String {
    let path = std::path::Path::new(path);
    let folder = std::fs::canonicalize(path.parent().unwrap()).unwrap();
    folder.join(path.file_name().unwrap()).to_string_lossy().into_owned()
}

/// An adopted Codex chat shows each turn's tool calls, not only its final message
/// (hq#2569 item 3): a reopened turn that ran three commands and edited two files replays
/// them as `tool_call` records, each settled by a `tool_call_update` with its output, before
/// the answer, so the pane's "Worked for" opens to "Ran 3 commands" and "Edited 2 files".
/// The edit carries each file's before and after text and +/- counts (the edited-files card).
///
/// The replayed records are also the pane's fixture
/// (`webviews/test/fixtures/adopted-codex-turn.events.json`, read by
/// `agent-pane-adopted-tool-calls.test.ts`): `ACPMUX_UPDATE_FIXTURES=1` rewrites it.
#[tokio::test]
async fn adopt_replays_a_codex_turns_commands_and_file_edits() {
    let (hub, mut c, root, project, chat) = adopt_setup().await;
    let rollout =
        root.join(format!("codex/sessions/2026/10/02/rollout-2026-10-02T09-00-00-{chat}.jsonl"));
    let fixture = include_str!("../fixtures/codex-rollout-tool-calls.jsonl")
        .replace("{ID}", &chat)
        .replace("{CWD}", &project.to_string_lossy());
    std::fs::write(&rollout, fixture).unwrap();

    let s = c.request(method::SESSION_NEW, adopt("fakecodex", &chat)).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let events = replayed(&hub, &id);
    write_pane_fixture(&events, &chat, &root);
    let kinds: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
    assert_eq!(
        kinds,
        [
            "turn_started",
            "user_message",
            "tool_call",
            "tool_call_update",
            "tool_call",
            "tool_call_update",
            "tool_call",
            "tool_call_update",
            "tool_call",
            "tool_call_update",
            "agent_message_chunk",
            "turn_end",
            "turn_result"
        ],
        "{events:#?}"
    );
    assert_eq!(events[1].msg["text"], "Bump the version to 1.3.0 and note it in the changelog");
    let calls: Vec<&Value> =
        events.iter().filter(|e| e.kind == "tool_call").map(update_of).collect();
    let commands: Vec<&str> = calls
        .iter()
        .filter_map(|u| u.pointer("/rawInput/command").and_then(Value::as_str))
        .collect();
    assert_eq!(
        commands,
        ["git status --short", "grep -n '^version' Cargo.toml", "sed -n 1,8p CHANGELOG.md"]
    );
    assert!(calls[..3].iter().all(|u| u["kind"] == "execute" && u["status"] == "in_progress"));
    assert_eq!(calls[0]["rawInput"]["cwd"], json!(project));
    // Each command settles with its output and exit code, at the time it ended.
    let done: Vec<&acpmux::store::EventRecord> =
        events.iter().filter(|e| e.kind == "tool_call_update").collect();
    let grep = update_of(done[1]);
    assert_eq!(grep["toolCallId"], "exec-2");
    assert_eq!(grep["status"], "completed");
    assert_eq!(grep["rawOutput"]["exit_code"], 0);
    assert_eq!(grep.pointer("/content/0/content/text"), Some(&json!("3:version = \"1.2.0\"\n")));
    let started =
        events.iter().find(|e| e.kind == "tool_call" && update_of(e)["toolCallId"] == "exec-2");
    assert_eq!(done[1].at - started.unwrap().at, 50, "the call ran 50ms");

    // The edit: one call over two files (in path order: Codex records them as a map), each a
    // diff with its before and after text.
    let edit = calls[3];
    assert_eq!(edit["kind"], "edit");
    let cargo = project.join("Cargo.toml").to_string_lossy().into_owned();
    let changelog = project.join("CHANGELOG.md").to_string_lossy().into_owned();
    assert_eq!(
        as_written(&edit["locations"]),
        json!([{"path": changelog, "line": 1}, {"path": cargo, "line": 1}])
    );
    // Beside each, its canonical path (hub/tool_paths.rs).
    assert_eq!(edit["locations"][1]["_meta"]["acpmux"]["canonicalPath"], canonical_in(&cargo));
    let edit_done = update_of(done[3]);
    assert_eq!(edit_done["status"], "completed");
    let diffs = edit_done["content"].as_array().unwrap();
    assert_eq!(diffs.len(), 2, "{edit_done}");
    assert_eq!(diffs[0]["type"], "diff");
    assert_eq!(diffs[0]["path"], changelog.as_str());
    assert!(
        diffs[0]["newText"].as_str().unwrap().contains("## 1.3.0\n- Bump the version to 1.3.0")
    );
    assert_eq!(diffs[1]["path"], cargo.as_str());
    assert!(diffs[1]["oldText"].as_str().unwrap().contains("version = \"1.2.0\""));
    assert!(diffs[1]["newText"].as_str().unwrap().contains("version = \"1.3.0\""));
    assert_eq!(
        edit["rawInput"]["changes"],
        json!([
            {"path": changelog, "type": "update", "additions": 3, "deletions": 0},
            {"path": cargo, "type": "update", "additions": 1, "deletions": 1}
        ])
    );

    // The final answer only (commentary is progress narration), after the work.
    let answer = &events[10];
    assert_eq!(
        update_of(answer).pointer("/content/text"),
        Some(&json!("Bumped demo to 1.3.0 and added a 1.3.0 entry to CHANGELOG.md."))
    );
    // Worked for 1m 32s: the prompt at 09:00:00, the answer at 09:01:32.
    assert_eq!(answer.at - events[1].at, 92_000);

    let _ = std::fs::remove_dir_all(root);
}

/// A reopened Codex turn whose patch failed shows the failed edit and its error, but none of
/// the edits it proposed: they never applied, so the pane draws no diff and counts no lines.
/// A hunk that did apply is marked as part of its file (`_meta.acpmux.fragment`), so the
/// edited-files card never offers a whole-file Undo it cannot do.
#[tokio::test]
async fn adopt_replays_a_failed_codex_patch_without_its_edits() {
    let (hub, mut c, root, project, chat) = adopt_setup().await;
    let rollout =
        root.join(format!("codex/sessions/2026/10/02/rollout-2026-10-02T09-00-00-{chat}.jsonl"));
    let cwd = project.to_string_lossy().into_owned();
    let change = |id: &str, status: &str, stderr: &str| {
        json!({"timestamp": "2026-10-02T10:00:10.000Z", "type": "event_msg", "payload": {
            "type": "item_completed", "thread_id": chat, "turn_id": "turn-1",
            "item": {"type": "FileChange", "id": id, "status": status,
                "changes": {format!("{cwd}/Cargo.toml"): {"type": "update", "move_path": null,
                    "unified_diff": "@@ -3,1 +3,1 @@\n-version = \"1.2.0\"\n+version = \"1.3.0\"\n"}},
                "stdout": "", "stderr": stderr}}})
    };
    let lines = [
        json!({"timestamp": "2026-10-02T09:59:59.900Z", "type": "session_meta", "payload": {"id": chat, "cwd": cwd, "originator": "Codex Desktop", "cli_version": "0.163.0"}}),
        json!({"timestamp": "2026-10-02T09:59:59.950Z", "type": "event_msg", "payload": {"type": "task_started", "turn_id": "turn-1"}}),
        json!({"timestamp": "2026-10-02T10:00:00.000Z", "type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Bump the version"}], "internal_chat_message_metadata_passthrough": {"content_item_kinds": ["user.text"]}}}),
        change("patch-1", "failed", "patch rejected: Cargo.toml changed on disk"),
        change("patch-2", "completed", ""),
        json!({"timestamp": "2026-10-02T10:00:20.000Z", "type": "response_item", "payload": {"type": "message", "role": "assistant", "phase": "final_answer", "content": [{"type": "output_text", "text": "Bumped it on the second try."}]}}),
        json!({"timestamp": "2026-10-02T10:00:20.100Z", "type": "event_msg", "payload": {"type": "task_complete", "turn_id": "turn-1"}}),
    ];
    let text: String = lines.iter().map(|l| format!("{l}\n")).collect();
    std::fs::write(&rollout, text).unwrap();

    let s = c.request(method::SESSION_NEW, adopt("fakecodex", &chat)).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let events = replayed(&hub, &id);
    let call = |id: &str, kind: &str| {
        events
            .iter()
            .filter(|e| e.kind == kind)
            .map(update_of)
            .find(|u| u["toolCallId"] == id)
            .cloned()
            .unwrap_or_else(|| panic!("no {kind} for {id}: {events:#?}"))
    };
    let cargo = project.join("Cargo.toml").to_string_lossy().into_owned();

    let failed = call("patch-1", "tool_call_update");
    assert_eq!(failed["status"], "failed");
    assert_eq!(
        failed["content"],
        json!([{"type": "content", "content": {"type": "text", "text": "patch rejected: Cargo.toml changed on disk"}}])
    );
    assert_eq!(
        call("patch-1", "tool_call")["rawInput"]["changes"],
        json!([{"path": cargo, "type": "update"}])
    );

    let applied = call("patch-2", "tool_call_update");
    assert_eq!(applied["status"], "completed");
    assert_eq!(
        as_written(&applied["content"]),
        json!([{"type": "diff", "path": cargo, "oldText": "version = \"1.2.0\"\n", "newText": "version = \"1.3.0\"\n", "_meta": {"acpmux": {"fragment": true}}}])
    );
    assert_eq!(applied["content"][0]["_meta"]["acpmux"]["canonicalPath"], canonical_in(&cargo));
    assert_eq!(
        call("patch-2", "tool_call")["rawInput"]["changes"],
        json!([{"path": cargo, "type": "update", "additions": 1, "deletions": 1}])
    );

    let _ = std::fs::remove_dir_all(root);
}

/// Checks (or with `ACPMUX_UPDATE_FIXTURES=1` rewrites) the pane's adopted-turn fixture: the
/// replayed records with the machine-specific folder and ids made stable, and numbered from 1
/// (`seq`, and the `turnSeq` that names the turn's start).
fn write_pane_fixture(events: &[acpmux::store::EventRecord], chat: &str, root: &std::path::Path) {
    let base = events[0].seq - 1;
    let records: Vec<Value> = events
        .iter()
        .map(|e| {
            let mut msg = e.msg.clone();
            if let Some(turn) = msg.get("turnSeq").and_then(Value::as_u64) {
                msg["turnSeq"] = json!(turn - base);
            }
            // The agent start's timing (`hub/history_timing.rs`) is this run's wall clock
            // (the fake agent's initialize took 29 ms here, 31 ms there): not in the fixture.
            if let Some(obj) = msg.as_object_mut() {
                let emptied = obj.get_mut("timing").and_then(Value::as_object_mut).map(|t| {
                    t.remove("agentStart");
                    t.is_empty()
                });
                if emptied == Some(true) {
                    obj.remove("timing");
                }
            }
            json!({"seq": e.seq - base, "at": e.at, "dir": e.dir, "kind": e.kind, "msg": msg})
        })
        .collect();
    // The canonical paths name the project by its real path (/private/tmp on macOS).
    let real = std::fs::canonicalize(root.join("project")).unwrap();
    let text = serde_json::to_string_pretty(&records)
        .unwrap()
        .replace(&real.to_string_lossy().into_owned(), "/home/dev/demo")
        .replace(&root.join("project").to_string_lossy().into_owned(), "/home/dev/demo")
        .replace(chat, "0199a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a60")
        + "\n";
    let path = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../webviews/test/fixtures/adopted-codex-turn.events.json"
    );
    if std::env::var("ACPMUX_UPDATE_FIXTURES").as_deref() == Ok("1") {
        std::fs::write(path, &text).unwrap();
    } else if let Ok(stored) = std::fs::read_to_string(path) {
        // A checkout without the webviews (a crate-only build) has nothing to check.
        assert_eq!(
            stored, text,
            "the pane's fixture is stale: rerun with ACPMUX_UPDATE_FIXTURES=1"
        );
    }
}

/// An adopted Claude Code chat shows its tool calls too: a `tool_use` replays as a
/// `tool_call` and its `tool_result` settles it (an error result fails it), before the answer.
#[tokio::test]
async fn adopt_replays_a_claude_turns_tool_calls() {
    let root = std::path::PathBuf::from("/tmp")
        .join(format!("acpmux-adopt-claude-tools-{}", uuid::Uuid::now_v7()));
    let claude = root.join("claude");
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let chat = session_id();
    let file = project.join("src/lib.rs").to_string_lossy().into_owned();
    let line = |kind: &str, content: Value, at: &str| {
        json!({"type": kind, "isSidechain": false, "cwd": project, "sessionId": chat,
               "timestamp": at, "message": {"role": kind, "content": content}})
    };
    let lines = [
        line("user", json!("Rename old_helper and run the tests"), "2026-10-02T10:00:00.000Z"),
        line(
            "assistant",
            json!([{"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "rg -n old_helper", "description": "Find uses"}}]),
            "2026-10-02T10:00:03.000Z",
        ),
        line(
            "user",
            json!([{"type": "tool_result", "tool_use_id": "toolu_1", "content": "src/lib.rs:3:fn old_helper() {}"}]),
            "2026-10-02T10:00:04.000Z",
        ),
        line(
            "assistant",
            json!([{"type": "tool_use", "id": "toolu_2", "name": "Edit", "input": {"file_path": file, "old_string": "fn old_helper() {}", "new_string": "fn new_helper() {}"}}]),
            "2026-10-02T10:00:06.000Z",
        ),
        line(
            "user",
            json!([{"type": "tool_result", "tool_use_id": "toolu_2", "content": [{"type": "text", "text": "The file has been updated."}]}]),
            "2026-10-02T10:00:07.000Z",
        ),
        line(
            "assistant",
            json!([{"type": "tool_use", "id": "toolu_3", "name": "Bash", "input": {"command": "cargo test -q"}}]),
            "2026-10-02T10:00:08.000Z",
        ),
        line(
            "user",
            json!([{"type": "tool_result", "tool_use_id": "toolu_3", "content": "error: 1 test failed", "is_error": true}]),
            "2026-10-02T10:00:30.000Z",
        ),
        line(
            "assistant",
            json!([{"type": "text", "text": "Renamed old_helper to new_helper; one test still fails."}]),
            "2026-10-02T10:00:40.000Z",
        ),
    ];
    let transcript = claude.join(format!("projects/p/{chat}.jsonl"));
    std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
    std::fs::write(&transcript, lines.iter().map(|l| format!("{l}\n")).collect::<String>())
        .unwrap();
    let (hub, mut c) = super::fork_through::claude_setup(&claude, &[]).await;

    let s = c.request(method::SESSION_NEW, adopt("claude", &chat)).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let events = replayed(&hub, &id);
    let kinds: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
    assert_eq!(
        kinds,
        [
            "turn_started",
            "user_message",
            "tool_call",
            "tool_call_update",
            "tool_call",
            "tool_call_update",
            "tool_call",
            "tool_call_update",
            "agent_message_chunk",
            "turn_end",
            "turn_result"
        ],
        "{events:#?}"
    );
    let calls: Vec<&Value> =
        events.iter().filter(|e| e.kind == "tool_call").map(update_of).collect();
    assert_eq!(calls[0]["kind"], "execute");
    assert_eq!(calls[0]["rawInput"]["command"], "rg -n old_helper");
    assert_eq!(calls[1]["kind"], "edit");
    assert_eq!(as_written(&calls[1]["locations"]), json!([{"path": file}]));
    let done: Vec<&Value> =
        events.iter().filter(|e| e.kind == "tool_call_update").map(update_of).collect();
    assert_eq!(done[0]["status"], "completed");
    assert_eq!(
        done[0].pointer("/content/0/content/text"),
        Some(&json!("src/lib.rs:3:fn old_helper() {}"))
    );
    assert_eq!(
        as_written(&done[1]["content"]),
        json!([{"type": "diff", "path": file, "oldText": "fn old_helper() {}", "newText": "fn new_helper() {}"}])
    );
    // src/ is not there: the canonical path is the project's real path and the rest as written.
    let real = std::fs::canonicalize(&project).unwrap().join("src/lib.rs");
    assert_eq!(done[1]["content"][0]["_meta"]["acpmux"]["canonicalPath"], json!(real));
    assert_eq!(done[2]["status"], "failed");
    assert_eq!(
        update_of(&events[8]).pointer("/content/text"),
        Some(&json!("Renamed old_helper to new_helper; one test still fails."))
    );
    let _ = std::fs::remove_dir_all(root);
}

/// A Claude Code store under a new folder with one finished chat of one turn: the folder, the
/// store (`CLAUDE_CONFIG_DIR`) and the chat's id.
fn claude_chat_of_one_turn() -> (std::path::PathBuf, std::path::PathBuf, String) {
    let root = std::path::PathBuf::from("/tmp")
        .join(format!("acpmux-adopt-claude-early-{}", uuid::Uuid::now_v7()));
    let claude = root.join("claude");
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let chat = session_id();
    let line = |kind: &str, content: Value, at: &str| {
        json!({"type": kind, "isSidechain": false, "cwd": project, "sessionId": chat,
               "timestamp": at, "message": {"role": kind, "content": content}})
    };
    let lines = [
        line("user", json!("What does the helper do?"), "2026-10-02T10:00:00.000Z"),
        line(
            "assistant",
            json!([{"type": "text", "text": "It trims the name."}]),
            "2026-10-02T10:00:05.000Z",
        ),
    ];
    let transcript = claude.join(format!("projects/p/{chat}.jsonl"));
    std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
    std::fs::write(&transcript, lines.iter().map(|l| format!("{l}\n")).collect::<String>())
        .unwrap();
    (root, claude, chat)
}

/// An adopted Claude Code chat's past is in its log before its harness starts: the turns come
/// from the transcript alone, so a client that reads the chat while `claude` starts already has
/// its rows. The start's own record (`resumed`) follows them.
#[tokio::test]
async fn adopt_shows_a_claude_chats_past_before_its_harness_starts() {
    let (root, claude, chat) = claude_chat_of_one_turn();
    let (hub, mut c) = super::fork_through::claude_setup(&claude, &[]).await;

    let s = c.request(method::SESSION_NEW, adopt("claude", &chat)).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let events = hub.events(&id, 0, 10_000).unwrap();
    let kinds: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
    let at = |kind: &str| {
        kinds.iter().position(|k| *k == kind).unwrap_or_else(|| panic!("no {kind} in {kinds:?}"))
    };
    // The harness resumed the chat (`resumed` is the start's record), after its past was logged.
    assert!(at("adopted") < at("user_message"), "{kinds:?}");
    assert!(at("turn_result") < at("resumed"), "the past is logged before the start: {kinds:?}");
    // Logged once: the start replays nothing more.
    assert_eq!(kinds.iter().filter(|k| **k == "user_message").count(), 1, "{kinds:?}");
    let _ = std::fs::remove_dir_all(root);
}

/// The connection that adopts a Claude Code chat hears the session's id (`_acpmux/adopt_shown`)
/// once the chat's past is logged, while `claude` still starts: its `session/new` answers only
/// when the harness runs, and a client that waited for that showed nothing meanwhile.
#[tokio::test]
async fn adopt_tells_its_connection_the_session_before_the_harness_starts() {
    let (root, claude, chat) = claude_chat_of_one_turn();
    // A slow start, so the log read at the notification is one of a harness still starting.
    let (hub, mut c) =
        super::fork_through::claude_setup(&claude, &[("FAKE_CLAUDE_INIT_DELAY_MS", "1500")]).await;
    c.next += 1;
    let request = c.next;
    let new = Message::request(request, method::SESSION_NEW, adopt("claude", &chat));
    c.tx.send(new.to_line()).await.unwrap();
    let mut shown: Option<Value> = None;
    let reply = loop {
        let line = tokio::time::timeout(Duration::from_secs(20), c.rx.recv())
            .await
            .expect("timeout waiting for the reply")
            .expect("connection closed");
        match Message::parse(&line).unwrap() {
            Message::Notification { method: m, params } if m == acpmux::hub::AdoptShown::METHOD => {
                let p = params.unwrap_or(Value::Null);
                let id = p["sessionId"].as_str().expect("the session's id").to_owned();
                let kinds: Vec<String> =
                    hub.events(&id, 0, 10_000).unwrap().into_iter().map(|e| e.kind).collect();
                assert!(kinds.iter().any(|k| k == "turn_result"), "the past reads: {kinds:?}");
                assert!(!kinds.iter().any(|k| k == "resumed"), "still starting: {kinds:?}");
                assert!(shown.replace(p).is_none(), "told once");
            }
            Message::Response { id, result, error } if id == request => {
                assert!(error.is_none(), "{:?}", error.map(|e| e.message));
                break result.unwrap_or(Value::Null);
            }
            _ => {}
        }
    };
    let shown = shown.expect("told before the reply");
    assert_eq!(
        shown,
        json!({"sessionId": reply["sessionId"], "harness": "claude", "agentSessionId": chat})
    );
    // Nobody is told of a chat that shows nothing before its start: a plain new chat.
    c.next += 1;
    let request = c.next;
    let plain = json!({"cwd": cwd(), "mcpServers": []});
    c.tx.send(Message::request(request, method::SESSION_NEW, plain).to_line()).await.unwrap();
    loop {
        let line = tokio::time::timeout(Duration::from_secs(20), c.rx.recv())
            .await
            .expect("timeout waiting for the reply")
            .expect("connection closed");
        match Message::parse(&line).unwrap() {
            Message::Notification { method: m, .. } => {
                assert_ne!(m, acpmux::hub::AdoptShown::METHOD)
            }
            Message::Response { id, error, .. } if id == request => {
                assert!(error.is_none(), "{:?}", error.map(|e| e.message));
                break;
            }
            _ => {}
        }
    }
    let _ = std::fs::remove_dir_all(root);
}

/// A Claude Code chat whose newest page holds tool calls alone (a long run of tools, its prompt
/// older than the page): the past is written once. The start does not replay a chat that showed
/// early, and the replay's own check for history reads messages only.
#[tokio::test]
async fn adopt_writes_a_claude_past_of_tool_calls_alone_once() {
    let root = std::path::PathBuf::from("/tmp")
        .join(format!("acpmux-adopt-claude-tools-alone-{}", uuid::Uuid::now_v7()));
    let claude = root.join("claude");
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let chat = session_id();
    let line = |kind: &str, content: Value, at: &str| {
        json!({"type": kind, "isSidechain": false, "cwd": project, "sessionId": chat,
               "timestamp": at, "message": {"role": kind, "content": content}})
    };
    let lines = [
        line(
            "assistant",
            json!([{"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "cargo test -q"}}]),
            "2026-10-02T10:00:03.000Z",
        ),
        line(
            "user",
            json!([{"type": "tool_result", "tool_use_id": "toolu_1", "content": "ok"}]),
            "2026-10-02T10:00:04.000Z",
        ),
    ];
    let transcript = claude.join(format!("projects/p/{chat}.jsonl"));
    std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
    std::fs::write(&transcript, lines.iter().map(|l| format!("{l}\n")).collect::<String>())
        .unwrap();
    let (hub, mut c) = super::fork_through::claude_setup(&claude, &[]).await;

    let s = c.request(method::SESSION_NEW, adopt("claude", &chat)).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let events = hub.events(&id, 0, 10_000).unwrap();
    let kinds: Vec<&str> = events.iter().map(|e| e.kind.as_str()).collect();
    assert_eq!(kinds.iter().filter(|k| **k == "tool_call").count(), 1, "logged once: {kinds:?}");
    assert_eq!(kinds.iter().filter(|k| **k == "turn_started").count(), 1, "{kinds:?}");
    assert_eq!(hub.resolve(&id).unwrap().meta().turn_count, 1, "one past turn, counted once");
    let _ = std::fs::remove_dir_all(root);
}

/// A Claude Code start that fails after the chat's past showed leaves no session behind: the
/// connection was told the session's id, its `session/new` answers the error, and the session is
/// no longer one of the hub's.
#[tokio::test]
async fn adopt_of_a_claude_chat_whose_start_fails_after_it_showed_removes_the_session() {
    let (root, claude, chat) = claude_chat_of_one_turn();
    let (hub, mut c) = super::fork_through::claude_setup(&claude, &[]).await;
    // The profile's program does not exist: the spawn fails, after the past was logged.
    hub.config.write().await.harnesses.get_mut("claude").unwrap().argv =
        vec!["/acpmux-test/no-such-claude".into()];
    c.next += 1;
    let request = c.next;
    let new = Message::request(request, method::SESSION_NEW, adopt("claude", &chat));
    c.tx.send(new.to_line()).await.unwrap();
    let mut shown: Option<String> = None;
    loop {
        let line = tokio::time::timeout(Duration::from_secs(60), c.rx.recv())
            .await
            .expect("timeout waiting for the reply")
            .expect("connection closed");
        match Message::parse(&line).unwrap() {
            Message::Notification { method: m, params } if m == acpmux::hub::AdoptShown::METHOD => {
                let p = params.unwrap_or(Value::Null);
                shown = Some(p["sessionId"].as_str().expect("the session's id").to_owned());
            }
            Message::Response { id, error, .. } if id == request => {
                assert!(error.is_some(), "a start that fails answers an error");
                break;
            }
            _ => {}
        }
    }
    let id = shown.expect("the chat showed before its start failed");
    // A spawn that fails removes the session before the reply (`discard_failed_creation`); the
    // wait is bounded for a removal that ends later, never a fixed wait.
    let gone = tokio::time::timeout(Duration::from_secs(20), async {
        while hub.sessions().iter().any(|s| s.id == id) {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await;
    assert!(gone.is_ok(), "the session is removed: {:?}", hub.sessions().len());
    let _ = std::fs::remove_dir_all(root);
}

/// A Claude Code transcript that gives no turn (its one record is not a message) shows nothing
/// before the start: nobody is told `_acpmux/adopt_shown`, and the chat opens as it did, with
/// its `session/new` answer.
#[tokio::test]
async fn adopt_of_a_claude_chat_with_no_turn_tells_nobody_before_the_start() {
    let root = std::path::PathBuf::from("/tmp")
        .join(format!("acpmux-adopt-claude-no-turn-{}", uuid::Uuid::now_v7()));
    let claude = root.join("claude");
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let chat = session_id();
    let record = json!({"type": "system", "subtype": "init", "isSidechain": false, "cwd": project,
                        "sessionId": chat, "timestamp": "2026-10-02T10:00:00.000Z"});
    let transcript = claude.join(format!("projects/p/{chat}.jsonl"));
    std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
    std::fs::write(&transcript, format!("{record}\n")).unwrap();
    let (hub, mut c) = super::fork_through::claude_setup(&claude, &[]).await;
    c.next += 1;
    let request = c.next;
    let new = Message::request(request, method::SESSION_NEW, adopt("claude", &chat));
    c.tx.send(new.to_line()).await.unwrap();
    let reply = loop {
        let line = tokio::time::timeout(Duration::from_secs(20), c.rx.recv())
            .await
            .expect("timeout waiting for the reply")
            .expect("connection closed");
        match Message::parse(&line).unwrap() {
            Message::Notification { method: m, .. } => {
                assert_ne!(m, acpmux::hub::AdoptShown::METHOD, "nothing showed")
            }
            Message::Response { id, result, error } if id == request => {
                assert!(error.is_none(), "{:?}", error.map(|e| e.message));
                break result.unwrap_or(Value::Null);
            }
            _ => {}
        }
    };
    let id = reply["sessionId"].as_str().unwrap();
    let kinds: Vec<String> =
        hub.events(id, 0, 10_000).unwrap().into_iter().map(|e| e.kind).collect();
    assert!(!kinds.iter().any(|k| k == "turn_started"), "no turn is logged: {kinds:?}");
    let _ = std::fs::remove_dir_all(root);
}

/// A process that holds `lock` the way a running Codex holds its thread writer lock (an
/// exclusive `flock`), until it is killed; returns once the lock is held. The kernel releases
/// it when the process ends, as it does for a `codex exec` that finished.
fn writer_lock_holder(lock: &std::path::Path) -> std::process::Child {
    use std::io::BufRead;
    let script = "import fcntl, sys, time\n\
                  f = open(sys.argv[1], 'a')\n\
                  fcntl.flock(f, fcntl.LOCK_EX)\n\
                  print('locked', flush=True)\n\
                  time.sleep(60)\n";
    let mut child = std::process::Command::new("python3")
        .args(["-c", script])
        .arg(lock)
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let mut line = String::new();
    std::io::BufReader::new(child.stdout.as_mut().unwrap()).read_line(&mut line).unwrap();
    assert_eq!(line.trim(), "locked");
    child
}

/// The pid of a process that ran and exited.
fn finished_pid() -> u32 {
    let mut done = std::process::Command::new("python3").args(["-c", "pass"]).spawn().unwrap();
    let pid = done.id();
    done.wait().unwrap();
    pid
}

/// A finished CLI run (a `codex exec` that exited) reopens directly, even just after it wrote
/// its transcript and while another Codex runs in the same folder: only a holder that still runs
/// counts (hq#2569 item 7: every finished session opened behind "still open in another
/// process"). Codex's holder is its thread writer lock, which the kernel releases when the
/// writer exits; the lock file itself stays on disk.
#[tokio::test]
async fn adopt_opens_a_finished_codex_run_directly() {
    let (hub, mut c, root, project, _) = adopt_setup().await;
    let done = session_id();
    let rollout =
        root.join(format!("codex/sessions/2026/10/02/rollout-2026-10-02T11-00-00-{done}.jsonl"));
    let record = json!({"type": "session_meta", "payload": {"id": done, "cwd": project}});
    // Just written: the run ended a moment ago.
    std::fs::write(&rollout, format!("{record}\n")).unwrap();
    let lock = root.join(format!("codex/thread-writer-locks/{done}.lock"));
    std::fs::create_dir_all(lock.parent().unwrap()).unwrap();
    std::fs::write(&lock, "").unwrap();
    // Another Codex in the chat's folder, holding some other chat.
    let mut other = harness_stand_in(&root.join("bin"), "codex", &project);

    // A writer that still runs holds the lock: refused, with no command line read.
    let mut writer = writer_lock_holder(&lock);
    let refused = c.request(method::SESSION_NEW, adopt("fakecodex", &done)).await.unwrap_err();
    assert!(refused.contains("open in another process"), "{refused}");
    assert!(hub.sessions().is_empty());
    let _ = writer.kill();
    let _ = writer.wait();

    // A writer paused between the home's coordination lock and the thread lock holds only the
    // coordination lock: the chat is busy, not free.
    let mut taking = writer_lock_holder(&lock.with_file_name(".coordination.lock"));
    let refused = c.request(method::SESSION_NEW, adopt("fakecodex", &done)).await.unwrap_err();
    assert!(refused.contains("open in another process"), "{refused}");
    assert!(hub.sessions().is_empty());
    let _ = taking.kill();
    let _ = taking.wait();

    // The writer exited: the lock is released and the chat opens directly.
    let opened = c.request(method::SESSION_NEW, adopt("fakecodex", &done)).await;
    let id = opened.expect("a finished Codex run reopens directly")["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(hub.resolve(&id).unwrap().meta().agent_session_id.as_deref(), Some(done.as_str()));
    let _ = other.kill();
    let _ = other.wait();
    let _ = std::fs::remove_dir_all(root);
}

/// A Claude Code chat whose `claude` quit reopens directly, though its transcript was just
/// written and another `claude` runs in the folder. Claude Code registers each running session
/// in `<config>/sessions/<pid>.json` (pid, session id, start time) and removes the file when it
/// quits; a crash leaves it, so an entry counts only while its pid runs and started before the
/// entry was written (a reused pid does not).
#[tokio::test]
async fn adopt_opens_a_finished_claude_chat_directly() {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_claude.py");
    let root = std::path::PathBuf::from("/tmp")
        .join(format!("acpmux-adopt-finished-{}", uuid::Uuid::now_v7()));
    let config_dir = root.join("claude");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fakeclaude": {
            "argv": ["python3", fake],
            "kind": "claude-stdio",
            "env": {"CLAUDE_CONFIG_DIR": config_dir},
        }},
        "defaultHarness": "fakeclaude",
        "permissionPolicy": "approve-all",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let chat = session_id();
    let transcript = config_dir.join(format!("projects/p/{chat}.jsonl"));
    std::fs::create_dir_all(transcript.parent().unwrap()).unwrap();
    std::fs::write(&transcript, format!("{}\n", json!({"type": "user", "cwd": project}))).unwrap();
    hub.set_harness_homes(HarnessHomes {
        claude: config_dir.clone(),
        codex: root.join("codex"),
        antigravity: root.join("antigravity"),
        antigravity_desktop: root.join("antigravity-desktop"),
    });
    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut c = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    c.request(method::INITIALIZE, json!({"protocolVersion": 1, "clientInfo": {"name": "test"}}))
        .await
        .unwrap();
    let sessions = config_dir.join("sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    let register = |pid: u32, started_at: u128| {
        let entry = json!({"pid": pid, "sessionId": chat, "cwd": project, "startedAt": started_at,
                           "kind": "interactive", "entrypoint": "cli"});
        std::fs::write(sessions.join(format!("{pid}.json")), entry.to_string()).unwrap();
    };
    let now_ms =
        || std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_millis();

    // Another `claude` in the chat's folder, holding some other chat.
    let mut other = harness_stand_in(&root.join("bin"), "claude", &project);
    // A `claude` that still runs this chat: refused, naming its pid.
    std::thread::sleep(Duration::from_millis(50));
    register(other.id(), now_ms());
    let refused = c.request(method::SESSION_NEW, adopt("fakeclaude", &chat)).await.unwrap_err();
    assert!(refused.contains("open in another process"), "{refused}");
    assert!(refused.contains(&other.id().to_string()), "{refused}");
    assert!(hub.sessions().is_empty());
    // The same pid with an entry older than the process: a pid reused by a later process (macOS
    // reads the start time; elsewhere the pid decides alone).
    if cfg!(target_os = "macos") {
        register(other.id(), now_ms() - 3_600_000);
        assert_eq!(acpmux::adopt_live::holder("claude", &chat, &config_dir), None);
    }
    let _ = std::fs::remove_file(sessions.join(format!("{}.json", other.id())));

    // The `claude` that ran it crashed: its entry stays, its pid is gone.
    register(finished_pid(), now_ms());
    let opened = c.request(method::SESSION_NEW, adopt("fakeclaude", &chat)).await;
    let id = opened.expect("a finished Claude Code chat reopens directly")["sessionId"]
        .as_str()
        .unwrap()
        .to_owned();
    assert_eq!(hub.resolve(&id).unwrap().meta().agent_session_id.as_deref(), Some(chat.as_str()));
    let _ = other.kill();
    let _ = other.wait();
    let _ = std::fs::remove_dir_all(root);
}

/// The file the fake Antigravity agent reads at each load for the turns another process ran
/// since (`FAKE_LOAD_REPLAY_FILE`: one `prompt<TAB>reply` per line).
fn later_turns(root: &std::path::Path) -> std::path::PathBuf {
    root.join("later-turns.tsv")
}

/// A hub whose fake harness is Antigravity-family and replays a past turn on its load, and a
/// fixture Antigravity store holding one conversation file (`conversations/<id>.db`).
/// Returns the hub, a client, the temp root, a project folder and the conversation's id.
async fn antigravity_setup()
-> (Arc<Hub>, TestClient, std::path::PathBuf, std::path::PathBuf, String) {
    let fake = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fake_agent.py");
    let root =
        std::path::PathBuf::from("/tmp").join(format!("acpmux-adopt-agy-{}", uuid::Uuid::now_v7()));
    let profile = HarnessProfile {
        kind: Default::default(),
        argv: vec!["python3".into(), fake.into()],
        env: BTreeMap::from([
            ("FAKE_LOAD_REPLAY_REPLY".to_owned(), "an earlier reply".to_owned()),
            // What a terminal ran since, when a test writes it (`later_turns`).
            ("FAKE_LOAD_REPLAY_FILE".to_owned(), later_turns(&root).display().to_string()),
        ]),
        description: None,
        fallback: None,
        family: Some("antigravity".into()),
        models: vec![],
        model: None,
        effort: None,
        policy: None,
    };
    let mut cfg = Config {
        harnesses: BTreeMap::from([("fakeagy".to_owned(), profile)]),
        default_harness: Some("fakeagy".into()),
        ..Default::default()
    };
    cfg.store.mode = StoreMode::Memory;
    cfg.permission_policy = PermissionPolicy::ApproveAll;
    let store = acpmux::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);

    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let id = session_id();
    let conversations = root.join("antigravity/conversations");
    std::fs::create_dir_all(&conversations).unwrap();
    std::fs::write(conversations.join(format!("{id}.db")), b"").unwrap();
    hub.set_harness_homes(HarnessHomes {
        claude: root.join("claude"),
        codex: root.join("codex"),
        antigravity: root.join("antigravity"),
        antigravity_desktop: root.join("antigravity-desktop"),
    });

    let (in_tx, in_rx) = mpsc::channel(64);
    let (out_tx, out_rx) = mpsc::channel(4096);
    tokio::spawn(serve_connection(hub.clone(), in_rx, out_tx));
    let mut client = TestClient { tx: in_tx, rx: out_rx, next: 0 };
    client
        .request(method::INITIALIZE, json!({"protocolVersion": 1, "clientInfo": {"name": "test"}}))
        .await
        .unwrap();
    (hub, client, root, project, id)
}

/// An Antigravity conversation started in a terminal opens as a chat: found by its file in the
/// store, loaded by the agent itself (ACP `session/load`), in the folder the adopt names (the
/// store records none acpmux reads), and it shows the turns the agent replayed on that load.
#[tokio::test]
async fn an_antigravity_chat_adopts_by_its_conversation_file_and_shows_its_replayed_past() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let meta = session.meta();
    assert_eq!(meta.agent_session_id.as_deref(), Some(chat.as_str()));
    assert_eq!(meta.cwd, project);
    let events = hub.events(&session.id, 0, 10_000).unwrap();
    assert!(events.iter().any(|e| e.dir == "out" && e.kind == "session/load"));
    assert!(!events.iter().any(|e| e.dir == "out" && e.kind == "session/new"));
    // The log keeps nothing of the replay itself; the turn built from it is what a client
    // draws, in a live turn's order.
    let shown: Vec<&str> = events
        .iter()
        .filter(|e| {
            matches!(
                e.kind.as_str(),
                "turn_started"
                    | "user_message"
                    | "agent_message_chunk"
                    | "turn_end"
                    | "turn_result"
            )
        })
        .map(|e| e.kind.as_str())
        .collect();
    assert_eq!(
        shown,
        ["turn_started", "user_message", "agent_message_chunk", "turn_end", "turn_result"]
    );
    let prompt = events.iter().find(|e| e.kind == "user_message").unwrap();
    assert_eq!(prompt.msg["text"], "replayed");
    let answer = events.iter().find(|e| e.kind == "agent_message_chunk").unwrap();
    assert_eq!(answer.msg["params"]["update"]["content"]["text"], "an earlier reply");
    assert_eq!(meta.title.as_deref(), Some("replayed"));

    // Adopting the same conversation again opens the same chat, and its past is not doubled.
    let again = c.request(method::SESSION_NEW, adopt("fakeagy", &chat)).await.unwrap();
    assert_eq!(again["sessionId"], id.as_str());
    let prompts = hub
        .events(&session.id, 0, 10_000)
        .unwrap()
        .iter()
        .filter(|e| e.kind == "user_message")
        .count();
    assert_eq!(prompts, 1);
    let _ = std::fs::remove_dir_all(root);
}

/// Fails closed, as every adopt does: a conversation the Antigravity store lacks is refused
/// before any agent starts, and a watch (which follows a transcript acpmux reads) is refused.
#[tokio::test]
async fn an_antigravity_adopt_refuses_an_unknown_conversation_and_a_watch() {
    let (hub, mut c, root, _, chat) = antigravity_setup().await;
    let missing = "0199a1b2-0000-7000-8000-000000000000";
    let unknown = c.request(method::SESSION_NEW, adopt("fakeagy", missing)).await;
    assert!(unknown.unwrap_err().contains("no antigravity session"));
    let mut watch = adopt("fakeagy", &chat);
    watch["_meta"]["acpmux"]["adopt"]["watch"] = json!(true);
    let refused = c.request(method::SESSION_NEW, watch).await.unwrap_err();
    assert!(refused.contains("only Claude Code and Codex chats can be watched"), "{refused}");
    assert!(hub.sessions().is_empty());
    let _ = std::fs::remove_dir_all(root);
}

/// The texts of the prompts chat `id` shows, oldest first.
fn shown_prompts(hub: &Hub, id: &str) -> Vec<String> {
    hub.events(id, 0, 10_000)
        .unwrap()
        .iter()
        .filter(|e| e.kind == "user_message")
        .filter_map(|e| e.msg["text"].as_str().map(str::to_owned))
        .collect()
}

/// A process the tests name as a terminal's Antigravity: a script called `agy` that runs until it
/// is told to stop (`/bin/sh <root>/agy`).
fn fake_terminal_agy(root: &std::path::Path) -> std::process::Child {
    let script = root.join("agy");
    // It waits on a pipe nobody writes, with no child process: an agent that runs a process it
    // started is not ended unasked (`terminal.works_below`).
    let waits = "#!/bin/sh\nmkfifo \"$0.wait\" 2>/dev/null\nread _ < \"$0.wait\"\n";
    std::fs::write(&script, waits).unwrap();
    std::process::Command::new("/bin/sh").arg(&script).spawn().unwrap()
}

/// `endsTerminal` for `child`, seen now, as the app names a terminal's agent.
fn ends_terminal(child: &std::process::Child) -> Value {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
    json!({"pid": child.id(), "seenMs": u64::try_from(now.as_millis()).unwrap()})
}

/// Whether `child` has exited.
fn exited(child: &mut std::process::Child) -> bool {
    child.try_wait().unwrap().is_some()
}

/// Only one process runs an Antigravity conversation. The chat hands it to a terminal and waits:
/// it takes no prompt and is tagged as held. When the terminal's process exits, the chat takes
/// the conversation back with no gesture and shows the turn the terminal ran, once.
#[tokio::test]
async fn an_antigravity_chat_takes_its_conversation_back_when_the_terminal_ends() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    assert_eq!(shown_prompts(&hub, &id), ["replayed"]);

    let mut terminal = fake_terminal_agy(&root);
    let released = hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    assert_eq!(released["resume"]["argv"], json!(["agy", "--conversation", chat]));
    // Antigravity names no conversation when it starts: the resume tells the terminal's cmux.
    assert_eq!(released["resume"]["report"]["agent"], "antigravity", "{released}");
    assert_eq!(released["resume"]["report"]["payload"]["conversation_id"], json!(chat));
    let watching = session.meta().watching.expect("the chat waits on the terminal");
    assert_eq!(watching.owner.as_ref().map(|o| o.pid), Some(terminal.id()));
    assert!(watching.terminal.is_none(), "no prompt of the chat goes into that terminal");
    assert_eq!(session.meta().tags.get("held").map(|t| t.value.as_str()), Some("terminal"));
    let refused = c
        .request(
            method::SESSION_PROMPT,
            json!({"sessionId": id, "prompt": [{"type": "text", "text": "from the chat"}]}),
        )
        .await;
    assert!(refused.is_err(), "the chat takes no prompt while the terminal holds the conversation");

    // The terminal runs a turn, then its agent ends.
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();
    terminal.kill().unwrap();
    terminal.wait().unwrap();
    for _ in 0..1000 {
        if shown_prompts(&hub, &id).len() == 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal"]);
    assert!(session.meta().watching.is_none(), "the chat runs its conversation again");
    assert!(!session.meta().tags.contains_key("held"));
    let events = hub.events(&id, 0, 10_000).unwrap();
    assert!(events.iter().any(|e| e.kind == "watch_taken_over"));
    // A switch that asks for the conversation after that finds nothing to take, and says so by
    // a reason the app reads as done (never a failure shown to the person).
    let nothing = hub.watch_take_over(&session, acpmux::adopt::IfLive::Refuse, None).await;
    let reason = nothing.unwrap_err().data.and_then(|d| d["reason"].as_str().map(str::to_owned));
    assert_eq!(reason.as_deref(), Some("watch.not_watching"));
    let _ = std::fs::remove_dir_all(root);
}

/// Switch to Chat on a terminal that runs an Antigravity conversation: the adopt names the
/// terminal's process, acpmux ends it, and only then loads the conversation. A process that is
/// not the agent is never signalled, and nothing opens.
#[tokio::test]
async fn an_antigravity_adopt_ends_the_terminal_agent_it_names_and_no_other_process() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut other = std::process::Command::new("sleep").arg("30").spawn().unwrap();
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    params["_meta"]["acpmux"]["endsTerminal"] = ends_terminal(&other);
    let refused = c.request(method::SESSION_NEW, params.clone()).await.unwrap_err();
    assert!(refused.contains("does not run this antigravity conversation"), "{refused}");
    assert!(!exited(&mut other), "a process that is not the agent keeps running");
    assert!(hub.sessions().is_empty());
    other.kill().unwrap();
    other.wait().unwrap();

    let mut terminal = fake_terminal_agy(&root);
    params["_meta"]["acpmux"]["endsTerminal"] = ends_terminal(&terminal);
    let s = c.request(method::SESSION_NEW, params.clone()).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    assert!(exited(&mut terminal), "the terminal's agent ended before the chat loaded");
    assert_eq!(shown_prompts(&hub, &id), ["replayed"]);

    // The process is gone at a second adopt (after Trust, the page adopts again): no error.
    let again = c.request(method::SESSION_NEW, params).await.unwrap();
    assert_eq!(again["sessionId"], id.as_str());
    let _ = std::fs::remove_dir_all(root);
}

/// A terminal that waits for the chat's turn can go first (the person interrupted its
/// `acpmux resume-here`, or closed its tab). The release ends there: the chat's agent is not
/// stopped for a process that is gone, and the chat runs its conversation as before.
#[tokio::test]
async fn a_release_whose_terminal_went_while_it_waited_hands_nothing_over() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let said = |text: &str| json!({"sessionId": id, "prompt": [{"type": "text", "text": text}]});

    let mut terminal = fake_terminal_agy(&root);
    let pid = terminal.id();
    let turn = c.request(method::SESSION_PROMPT, said("work-for: 3"));
    let hand_off = async {
        for _ in 0..1000 {
            if hub.session_summary(&session)["status"] == "running" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        let (waiter, waits_for) = (hub.clone(), session.clone());
        let release =
            tokio::spawn(
                async move { waiter.release_to_watch(&waits_for, Some(pid), false).await },
            );
        terminal.kill().unwrap();
        terminal.wait().unwrap();
        tokio::time::timeout(Duration::from_secs(20), release).await.unwrap().unwrap()
    };
    let (turn, released) = tokio::join!(turn, hand_off);
    let refused = released.expect_err("no process is left to take the conversation");
    let reason = refused.data.as_ref().and_then(|d| d["reason"].as_str());
    assert_eq!(reason, Some("watch.requester_gone"), "{refused:?}");
    turn.expect("the chat's turn ran to its end");
    assert!(session.meta().watching.is_none(), "the chat still runs its conversation");
    assert!(!session.meta().tags.contains_key("held"), "{:?}", session.meta().tags);
    // Its agent was never stopped: the next prompt runs at once.
    c.request(method::SESSION_PROMPT, said("after")).await.expect("the chat takes a prompt");
    let _ = std::fs::remove_dir_all(root);
}

/// Only one process runs an Antigravity conversation. A chat that runs it is not released to a
/// terminal while another terminal outside acpmux still runs the same conversation (resumed
/// there by hand): the chat's agent keeps running, and no second terminal starts on it.
#[tokio::test]
async fn an_antigravity_chat_is_not_released_while_another_terminal_runs_its_conversation() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let session = hub.resolve(s["sessionId"].as_str().unwrap()).unwrap();
    // A terminal that runs the conversation beside the chat: its command names it.
    let script = root.join("agy");
    // It waits on a pipe nobody writes, with no child process: an agent that runs a process it
    // started is not ended unasked (`terminal.works_below`).
    let waits = "#!/bin/sh\nmkfifo \"$0.wait\" 2>/dev/null\nread _ < \"$0.wait\"\n";
    std::fs::write(&script, waits).unwrap();
    let mut beside = std::process::Command::new("/bin/sh")
        .args([script.to_str().unwrap(), "--conversation", &chat])
        .spawn()
        .unwrap();
    let mut terminal = fake_terminal_agy(&root);
    let refused = hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap_err();
    let reason = refused.data.as_ref().and_then(|d| d["reason"].as_str());
    assert_eq!(reason, Some("adopt.live"), "{refused:?}");
    assert!(session.meta().watching.is_none(), "the chat still runs its conversation");
    // Once that terminal's agent is gone, the hand-off goes through.
    beside.kill().unwrap();
    beside.wait().unwrap();
    let released = hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    assert_eq!(released["resume"]["argv"], json!(["agy", "--conversation", chat]));
    terminal.kill().unwrap();
    terminal.wait().unwrap();
    let _ = std::fs::remove_dir_all(root);
}

/// An adopt that names a conversation no store holds (a wrong id, a terminal agent's process
/// marker) is refused before anything ends: the terminal's agent keeps running, so a switch
/// that cannot open the chat never costs the person their terminal session.
#[tokio::test]
async fn an_antigravity_adopt_of_no_conversation_leaves_the_terminal_agent_running() {
    let (hub, mut c, root, project, _) = antigravity_setup().await;
    let mut terminal = fake_terminal_agy(&root);
    for (id, why) in [
        ("0199a1b2-0000-7000-8000-000000000000", "no antigravity session"),
        ("pid:4242", "is not a session id"),
    ] {
        let mut params = adopt("fakeagy", id);
        params["cwd"] = json!(project);
        params["_meta"]["acpmux"]["endsTerminal"] = ends_terminal(&terminal);
        let refused = c.request(method::SESSION_NEW, params).await.unwrap_err();
        assert!(refused.contains(why), "{refused}");
        assert!(!exited(&mut terminal), "the terminal's agent keeps running ({id})");
    }
    assert!(hub.sessions().is_empty());
    terminal.kill().unwrap();
    terminal.wait().unwrap();
    let _ = std::fs::remove_dir_all(root);
}

/// Switch to Chat on the terminal a chat handed its Antigravity conversation to: the same chat
/// opens (never a second one), the terminal's agent ends, and the chat shows what it ran.
#[tokio::test]
async fn an_antigravity_adopt_from_the_terminal_gives_the_conversation_back_to_its_chat() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params.clone()).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let mut terminal = fake_terminal_agy(&root);
    hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();

    params["_meta"]["acpmux"]["endsTerminal"] = ends_terminal(&terminal);
    let again = c.request(method::SESSION_NEW, params).await.unwrap();
    assert_eq!(again["sessionId"], id.as_str());
    assert!(exited(&mut terminal));
    for _ in 0..1000 {
        if shown_prompts(&hub, &id).len() == 2 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal"]);
    assert!(session.meta().watching.is_none());
    assert_eq!(hub.sessions().len(), 1);
    let _ = std::fs::remove_dir_all(root);
}

/// Waits until chat `id` shows `count` prompts (a load's replay became turns), at most 10 s.
async fn until_prompts(hub: &Hub, id: &str, count: usize) {
    for _ in 0..1000 {
        if shown_prompts(hub, id).len() == count {
            break;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

/// The chat's own Switch to Chat has the chat and not its terminal: `endsOwner` ends the
/// terminal process acpmux itself recorded when the chat handed the conversation over, and the
/// chat then shows what that terminal ran. Asked again with the owner gone, it ends nothing.
#[tokio::test]
async fn a_held_antigravity_chat_takes_its_conversation_back_from_the_owner_acpmux_recorded() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let mut terminal = fake_terminal_agy(&root);
    hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();

    c.request("_acpmux/watch_take_over", json!({"sessionId": id, "endsOwner": true}))
        .await
        .unwrap();
    assert!(exited(&mut terminal), "the recorded owner ended before the chat loaded");
    until_prompts(&hub, &id, 2).await;
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal"]);
    assert!(session.meta().watching.is_none());
    assert!(!session.meta().tags.contains_key("held"));

    // The chat runs its conversation: no owner is recorded, so a second ask has none to end.
    let mut bystander = fake_terminal_agy(&root);
    let again =
        c.request("_acpmux/watch_take_over", json!({"sessionId": id, "endsOwner": true})).await;
    assert!(again.is_err(), "a chat that watches nothing has nothing to take");
    assert!(!exited(&mut bystander), "no process is ended for a chat with no recorded owner");
    bystander.kill().unwrap();
    bystander.wait().unwrap();
    let _ = std::fs::remove_dir_all(root);
}

/// A reply typed in a held chat goes with its take over: the page sends it as soon as the chat
/// runs its conversation, while the chat's agent still loads. It is admitted after that load, so
/// the turns the terminal ran show before it, in the conversation's own order.
#[tokio::test]
async fn a_reply_sent_with_the_take_over_shows_after_the_turns_the_terminal_ran() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    let mut terminal = fake_terminal_agy(&root);
    hub.release_to_watch(&session, Some(terminal.id()), false).await.unwrap();
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();

    let taking = {
        let (hub, session) = (hub.clone(), session.clone());
        let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap();
        let ends = acpmux::adopt::EndsTerminal {
            pid: terminal.id(),
            seen_ms: u64::try_from(now.as_millis()).unwrap(),
            stops_work: false,
        };
        tokio::spawn(async move {
            hub.watch_take_over(&session, acpmux::adopt::IfLive::Refuse, Some(ends)).await
        })
    };
    // The page's own wait: the chat no longer watches.
    for _ in 0..2000 {
        if session.meta().watching.is_none() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(session.meta().watching.is_none());
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "from the chat"}]}),
    )
    .await
    .unwrap();
    taking.await.unwrap().unwrap();
    assert!(exited(&mut terminal));
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal", "from the chat"]);
    let _ = std::fs::remove_dir_all(root);
}

/// A person resumed a chat's Antigravity conversation in a terminal by hand, beside the chat
/// (nothing was handed over). Switch to Chat on that terminal ends its agent, and the chat's own
/// idle agent starts again, so the chat shows the turns the terminal ran before any prompt.
#[tokio::test]
async fn a_terminal_that_ran_beside_an_antigravity_chat_ends_and_the_chat_shows_its_turns() {
    let (hub, mut c, root, project, chat) = antigravity_setup().await;
    let mut params = adopt("fakeagy", &chat);
    params["cwd"] = json!(project);
    let s = c.request(method::SESSION_NEW, params).await.unwrap();
    let id = s["sessionId"].as_str().unwrap().to_owned();
    let session = hub.resolve(&id).unwrap();
    assert!(session.meta().watching.is_none());
    let mut terminal = fake_terminal_agy(&root);
    std::fs::write(later_turns(&root), "ran in the terminal\tdone there\n").unwrap();

    c.request(
        "_acpmux/watch_take_over",
        json!({"sessionId": id, "endsTerminal": ends_terminal(&terminal)}),
    )
    .await
    .unwrap();
    assert!(exited(&mut terminal));
    until_prompts(&hub, &id, 2).await;
    assert_eq!(shown_prompts(&hub, &id), ["replayed", "ran in the terminal"]);
    // The chat still takes a prompt of its own.
    c.request(
        method::SESSION_PROMPT,
        json!({"sessionId": id, "prompt": [{"type": "text", "text": "from the chat"}]}),
    )
    .await
    .unwrap();
    let _ = std::fs::remove_dir_all(root);
}
