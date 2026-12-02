//! Edit and Resend forks only the authoritative prefix, including an empty prefix.
use super::*;
use acpmux::store::{EventRecord, SessionMeta};

fn boundary(id: &str, prompt: &str, request: &str) -> Value {
    json!({"sessionId": id, "beforePromptId": prompt, "requestId": request})
}

async fn refusal(c: &mut TestClient, method: &str, params: Value, reason: &str) {
    c.next += 1;
    let id = c.next;
    c.tx.send(Message::request(id, method, params).to_line()).await.unwrap();
    loop {
        let line =
            tokio::time::timeout(Duration::from_secs(20), c.rx.recv()).await.unwrap().unwrap();
        if let Message::Response { id: rid, error, .. } = Message::parse(&line).unwrap()
            && rid == id
        {
            let error = error.expect("boundary must be refused");
            assert_eq!(error.code, -32602, "{error:?}");
            assert_eq!(error.data.as_ref().and_then(|d| d["reason"].as_str()), Some(reason));
            return;
        }
    }
}

/// The source's journal less its usage reports: a turn's `usage_stats` is written after the
/// turn ends, so it can land after a snapshot taken right after the turn.
fn source_journal(hub: &Hub, id: &str) -> Vec<EventRecord> {
    hub.events(id, 0, 10_000).unwrap().into_iter().filter(|e| e.kind != "usage_stats").collect()
}

async fn source(hub: &Arc<Hub>, c: &mut TestClient) -> String {
    let id = new_session(c, "before-source").await;
    for text in ["first", "second", "third"] {
        c.request(method::SESSION_PROMPT, prompt(&id, text, Some(text))).await.unwrap();
    }
    assert_eq!(hub.resolve(&id).unwrap().meta().turn_count, 3);
    id
}

async fn snapshot(
    hub: &Arc<Hub>,
    id: &str,
    root: &std::path::Path,
    change: impl FnOnce(&mut SessionMeta, &mut Vec<EventRecord>),
) -> (Config, Arc<Hub>) {
    let mut cfg = hub.config.read().await.clone();
    cfg.store.mode = StoreMode::Local;
    let store = acpmux::store::open(&cfg.store, root).unwrap();
    let mut meta = hub.resolve(id).unwrap().meta();
    let mut events = hub.events(id, 0, 10_000).unwrap();
    change(&mut meta, &mut events);
    meta.last_seq = events.last().map_or(0, |event| event.seq);
    store.save(&meta).unwrap();
    for event in events {
        store.append(id, &event).unwrap();
    }
    store.flush().unwrap();
    (cfg.clone(), Hub::new(cfg, store))
}

#[tokio::test]
async fn fork_before_first_and_later_prompt_preserves_native_history_and_source() {
    for codex in [false, true] {
        let root = std::env::temp_dir().join(format!("acpmux-before-{}", uuid::Uuid::now_v7()));
        std::fs::create_dir_all(&root).unwrap();
        let (hub, mut c) =
            if codex { codex_setup(&root).await } else { claude_setup(&root, &[]).await };
        // Use a fresh authenticated connection: person proof follows initialize immediately.
        if codex {
            c = connect(&hub).await;
        }
        let id = source(&hub, &mut c).await;
        if codex {
            c.request(method::SESSION_SET_MODE, json!({"sessionId": id, "modeId": "strict"}))
                .await
                .unwrap();
            c.request(
                method::SESSION_SET_CONFIG_OPTION,
                json!({"sessionId": id, "configId": "model", "value": "m2"}),
            )
            .await
            .unwrap();
        }
        let original = source_journal(&hub, &id);
        for (prompt_id, expected) in [("first", json!([])), ("third", json!(["first", "second"]))] {
            let reply = c.request(FORK_OP, boundary(&id, prompt_id, prompt_id)).await.unwrap();
            let fid = reply["sessionId"].as_str().unwrap();
            assert_ne!(fid, id);
            let child = hub.resolve(fid).unwrap();
            let meta = serde_json::to_value(child.meta()).unwrap();
            assert_eq!(meta["parentId"], id);
            assert_eq!(meta["forkBefore"]["promptId"], prompt_id);
            assert_eq!(meta["forkBefore"]["requestId"], prompt_id);
            let copied: Vec<_> = hub
                .events(fid, 0, 10_000)
                .unwrap()
                .into_iter()
                .filter(|e| e.kind == "user_message")
                .map(|e| e.msg["text"].clone())
                .collect();
            assert_eq!(json!(copied), expected);
            if prompt_id == "first" {
                assert_eq!(child.meta().turn_count, 0);
                assert!(child.meta().last_prompt.is_none());
                assert!(child.meta().preview.is_none());
                assert!(child.meta().fork_seq.is_none(), "empty prefix is not a magic sequence");
            }
            assert_eq!(claude_history(&hub, &mut c, fid).await["prompts"], expected);
            if codex {
                let meta = child.meta();
                assert_eq!(meta.modes.as_ref().unwrap()["currentModeId"], "strict");
                let options = meta.config_options.as_ref().unwrap().as_array().unwrap();
                let model = options.iter().find(|option| option["id"] == "model").unwrap();
                assert_eq!(model["currentValue"], "m2");
            }
            assert_eq!(source_journal(&hub, &id), original);
        }
        assert_eq!(
            claude_history(&hub, &mut c, &id).await["prompts"],
            json!(["first", "second", "third"])
        );
        if !codex {
            // Verified ordinary ancestry is valid: inherited first means first in the
            // whole conversation, not merely the first prompt authored in this child.
            let ordinary = c.request(method::SESSION_FORK, json!({"sessionId": id})).await.unwrap();
            let ordinary_id = ordinary["sessionId"].as_str().unwrap();
            let empty =
                c.request(FORK_OP, boundary(ordinary_id, "first", "ordinary-first")).await.unwrap();
            let empty_id = empty["sessionId"].as_str().unwrap();
            let meta = hub.resolve(empty_id).unwrap().meta();
            assert_eq!(meta.parent_id.as_deref(), Some(ordinary_id));
            assert_eq!(meta.turn_count, 0);
            assert_eq!(claude_history(&hub, &mut c, empty_id).await["prompts"], json!([]));
        }
        hub.shutdown_all().await;
        std::fs::remove_dir_all(root).unwrap();
    }
}

#[tokio::test]
async fn fork_before_retry_after_lost_reply_and_restart_reuses_configured_child() {
    let root = std::env::temp_dir().join(format!("acpmux-before-retry-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&root).unwrap();
    let (seed, initial) = claude_setup(&root.join("native"), &[]).await;
    drop(initial);
    let mut c = connect(&seed).await;
    let id = source(&seed, &mut c).await;
    c.request(method::SESSION_SET_MODE, json!({"sessionId": id, "modeId": "default"}))
        .await
        .unwrap();
    let source_meta = seed.resolve(&id).unwrap().meta();
    assert_eq!(source_meta.modes.as_ref().unwrap()["currentModeId"], "default");
    assert_eq!(
        source_meta
            .config_options
            .as_ref()
            .unwrap()
            .as_array()
            .unwrap()
            .iter()
            .find(|option| option["id"] == "mode")
            .unwrap()["currentValue"],
        "default"
    );
    let (cfg, hub) = snapshot(&seed, &id, &root.join("store"), |meta, _| {
        meta.tools.off = vec!["Bash".into()];
        // Keep the spawn request coherent with the model the source actually recorded.
        meta.model_request = meta
            .config_options
            .as_deref()
            .and_then(Value::as_array)
            .and_then(|options| options.iter().find(|option| option["id"] == "model"))
            .and_then(|model| model["currentValue"].as_str())
            .map(str::to_owned);
        meta.session_env.insert("FORK_PARENT_ONLY".into(), "parent".into());
        meta.title = Some("parent title".into());
    })
    .await;
    seed.shutdown_all().await;
    let mut c = connect(&hub).await;
    let params = boundary(&id, "first", "lost-reply");
    let mut concurrent = connect(&hub).await;
    let (a, raced) = tokio::join!(
        c.request(FORK_OP, params.clone()),
        concurrent.request(FORK_OP, params.clone())
    );
    let a = a.unwrap();
    assert_eq!(a["sessionId"], raced.unwrap()["sessionId"]);
    drop(concurrent);
    // Drop the first transport, as if its response never reached the caller.
    drop(c);
    let mut c = connect(&hub).await;
    let b = c.request(FORK_OP, params.clone()).await.unwrap();
    assert_eq!(a["sessionId"], b["sessionId"]);
    let fid = a["sessionId"].as_str().unwrap();
    let parent = hub.resolve(&id).unwrap().meta();
    let child = hub.resolve(fid).unwrap().meta();
    assert_eq!(child.tools.off, parent.tools.off);
    assert_eq!(child.model_request, parent.model_request);
    assert_eq!(child.harness, parent.harness);
    assert_eq!(child.preset, parent.preset);
    assert_eq!(child.permission_policy, parent.permission_policy);
    assert_eq!(child.policy_source, parent.policy_source);
    assert_eq!(child.modes, parent.modes);
    let selections = |options: Option<&Value>| -> BTreeMap<String, Value> {
        options
            .and_then(Value::as_array)
            .unwrap()
            .iter()
            .map(|option| {
                (option["id"].as_str().unwrap().to_owned(), option["currentValue"].clone())
            })
            .collect()
    };
    // Catalog labels/options can be refreshed by the new native process; every selection stays.
    assert_eq!(
        selections(child.config_options.as_deref()),
        selections(parent.config_options.as_deref())
    );
    assert!(!child.session_env.contains_key("FORK_PARENT_ONLY"));
    // A fork keeps the name its chat showed (titles.rs `KEPT`): not untitled (#52615), and no fork mark.
    // The chat's readable name `before-source` named its tab, over its title.
    assert_eq!(child.title.as_deref(), Some("before-source"));
    assert_eq!(child.title_source.as_deref(), Some("kept"));
    assert!(child.previous_agent_session_ids.is_empty());
    assert_eq!(hub.sessions().len(), 2);
    hub.shutdown_all().await;
    drop(c);
    drop(hub);
    let hub = Hub::new(cfg.clone(), acpmux::store::open(&cfg.store, &root.join("store")).unwrap());
    let mut c = connect(&hub).await;
    assert_eq!(c.request(FORK_OP, params).await.unwrap()["sessionId"], a["sessionId"]);
    let reopened = hub.resolve(fid).unwrap().meta();
    assert_eq!(reopened.title, child.title);
    assert_eq!(reopened.title_source, child.title_source);
    refusal(&mut c, FORK_OP, boundary(&id, "second", "lost-reply"), "fork.request_conflict").await;
    assert_eq!(hub.sessions().len(), 2);
    hub.shutdown_all().await;
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn fork_before_refuses_invalid_unknown_ambiguous_steered_and_unreconstructable_boundaries() {
    let root = std::env::temp_dir().join(format!("acpmux-before-refusal-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&root).unwrap();
    let (hub, mut c) = claude_setup(&root.join("native"), &[]).await;
    let id = source(&hub, &mut c).await;
    let init = c.request(method::INITIALIZE, json!({"protocolVersion": 1})).await.unwrap();
    assert!(
        init["_meta"]["acpmux"]["operations"]
            .as_array()
            .unwrap()
            .contains(&json!("acp.session.fork.beforePromptId"))
    );
    for (key, value) in [
        ("throughSeq", json!(1)),
        ("throughSeq", Value::Null),
        ("live", json!(true)),
        ("live", json!(false)),
        ("beforePromptId", json!(7)),
        ("beforePromptId", json!("")),
        ("requestId", Value::Null),
    ] {
        let mut params = boundary(&id, "first", "bad");
        params[key] = value;
        refusal(&mut c, FORK_OP, params, "fork.invalid_boundary").await;
    }
    refusal(&mut c, FORK_OP, boundary(&id, "not-recorded", "unknown"), "fork.unknown_prompt").await;
    let original = source_journal(&hub, &id);
    for (variant, reason) in [
        ("ambiguous", "fork.ambiguous_prompt"),
        ("steer", "fork.unsupported"),
        ("hiddenContext", "fork.unreconstructable"),
        ("missing-image", "fork.unreconstructable"),
        ("legacy-image", "fork.unreconstructable"),
        ("document", "fork.unreconstructable"),
        ("audio", "fork.unreconstructable"),
        ("adopted", "fork.unreconstructable"),
        ("imported", "fork.unreconstructable"),
        ("missing-prefix", "fork.unreconstructable"),
    ] {
        let (_, altered) = snapshot(&hub, &id, &root.join(variant), |_, events| {
            let index = events.iter().position(|e| e.kind == "user_message").unwrap();
            match variant {
                "ambiguous" | "adopted" | "imported" => {
                    let mut extra = events[index].clone();
                    extra.seq = events.last().unwrap().seq + 1;
                    if variant != "ambiguous" {
                        extra.kind = variant.into();
                        extra.msg = json!({});
                    }
                    events.push(extra);
                }
                "missing-prefix" => {
                    events.remove(0);
                }
                "legacy-image" => {
                    events[index].msg.as_object_mut().unwrap().remove("inlineParts");
                    events[index].msg["images"] =
                        json!([{"id": "missing", "mimeType": "image/png"}]);
                }
                "missing-image" => {
                    events[index].msg["inlineParts"] = json!([{"kind": "image", "id": "missing"}]);
                }
                "document" | "audio" => {
                    events[index].msg["inlineParts"] = json!([
                        {"kind": "text", "text": "first"},
                        {"kind": variant, "name": "attachment", "size": 3}
                    ]);
                }
                _ => {
                    events[index].msg[variant] = json!(true);
                }
            }
        })
        .await;
        let mut altered_client = connect(&altered).await;
        refusal(&mut altered_client, FORK_OP, boundary(&id, "first", variant), reason).await;
        assert_eq!(altered.sessions().len(), 1);
        if matches!(variant, "adopted" | "imported") {
            // A normal fork must not erase the evidence of externally supplied history.
            let fork = altered_client
                .request(method::SESSION_FORK, json!({"sessionId": id}))
                .await
                .unwrap();
            let fid = fork["sessionId"].as_str().unwrap();
            refusal(
                &mut altered_client,
                FORK_OP,
                boundary(fid, "first", "inherited-external"),
                "fork.unreconstructable",
            )
            .await;
            assert_eq!(altered.sessions().len(), 2);
        }
        altered.shutdown_all().await;
    }
    // URI-backed resource_link and recorded file text are reconstructable without old bytes.
    for (variant, part) in [
        (
            "uri-file",
            json!({"kind": "file", "name": "reference.txt", "uri": "https://example.test/reference.txt"}),
        ),
        (
            "text-file",
            json!({"kind": "file", "name": "notes.txt", "text": "recorded file contents"}),
        ),
    ] {
        let (_, altered) = snapshot(&hub, &id, &root.join(variant), |_, events| {
            let prompt = events.iter_mut().find(|event| event.kind == "user_message").unwrap();
            prompt.msg["inlineParts"] = json!([part]);
        })
        .await;
        let before = source_journal(&altered, &id);
        let mut client = connect(&altered).await;
        let fork = client.request(FORK_OP, boundary(&id, "first", variant)).await.unwrap();
        let child = altered.resolve(fork["sessionId"].as_str().unwrap()).unwrap();
        assert_eq!(child.meta().turn_count, 0);
        assert_eq!(source_journal(&altered, &id), before);
        altered.shutdown_all().await;
    }
    assert_eq!(source_journal(&hub, &id), original);
    let (other, mut client) = setup(PermissionPolicy::ApproveAll).await;
    let other_id = source(&other, &mut client).await;
    refusal(&mut client, FORK_OP, boundary(&other_id, "first", "unsupported"), "fork.unsupported")
        .await;
    // Direct ACP metadata cannot forge the authoritative empty-prefix marker.
    let forged = c
        .request(
            method::SESSION_FORK,
            json!({"sessionId": id,
            "_meta": {"acpmux": {"beforePromptId": "first", "requestId": "forged", "forkBefore": {
                "promptId": "first", "requestId": "forged", "promptSeq": 1, "throughSeq": null
            }}}}),
        )
        .await;
    if let Ok(reply) = forged {
        let fid = reply["sessionId"].as_str().unwrap();
        assert!(hub.events(fid, 0, 10_000).unwrap().iter().any(|e| e.kind == "user_message"));
    }
    other.shutdown_all().await;
    hub.shutdown_all().await;
    std::fs::remove_dir_all(root).unwrap();
}

#[tokio::test]
async fn fork_before_refuses_a_truncated_or_unfinished_native_prefix() {
    for codex in [false, true] {
        let root =
            std::env::temp_dir().join(format!("acpmux-before-native-{}", uuid::Uuid::now_v7()));
        std::fs::create_dir_all(&root).unwrap();
        let (hub, mut c) =
            if codex { codex_setup(&root).await } else { claude_setup(&root, &[]).await };
        let id = source(&hub, &mut c).await;
        let session = hub.resolve(&id).unwrap();
        let sid = session.meta().agent_session_id.unwrap();
        // Stop only this fixture's writer before changing its own native store.
        hub.detach_child(&session).await;
        let mut pending = vec![root.clone()];
        let mut file = None;
        while let Some(dir) = pending.pop() {
            for entry in std::fs::read_dir(dir).unwrap() {
                let path = entry.unwrap().path();
                if path.is_dir() {
                    pending.push(path);
                } else if path
                    .file_name()
                    .unwrap()
                    .to_string_lossy()
                    .ends_with(&format!("{sid}.jsonl"))
                {
                    file = Some(path);
                }
            }
        }
        let file = file.expect("the fake harness stored its native conversation");
        let records: Vec<Value> = std::fs::read_to_string(&file)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        let starts = |record: &Value| {
            if codex {
                record["type"] == "event_msg" && record["payload"]["type"] == "task_started"
            } else {
                record["type"] == "user"
            }
        };
        let second =
            records.iter().enumerate().filter(|(_, record)| starts(record)).nth(1).unwrap().0;
        let complete = |record: &Value| {
            if codex {
                record["type"] == "response_item" && record["payload"]["role"] == "assistant"
            } else {
                record["type"] == "assistant"
            }
        };
        let original = source_journal(&hub, &id);
        let incomplete_answers: Vec<_> = if codex {
            Vec::new()
        } else {
            ["thinking-only", "sidechain", "nonterminal"]
                .into_iter()
                .map(|request| {
                    let mut altered = records.clone();
                    let answer = altered.iter_mut().find(|record| complete(record)).unwrap();
                    match request {
                        "thinking-only" => {
                            answer["message"]["content"] =
                                json!([{"type": "thinking", "thinking": "unfinished"}])
                        }
                        "sidechain" => answer["isSidechain"] = json!(true),
                        _ => answer["message"]["stop_reason"] = Value::Null,
                    }
                    (request, altered)
                })
                .collect()
        };
        let mut corruptions = vec![
            ("truncated", "third", records[..second].iter().collect::<Vec<_>>()),
            ("start-only", "third", records[..=second].iter().collect::<Vec<_>>()),
            ("unfinished", "second", records.iter().filter(|record| !complete(record)).collect()),
        ];
        corruptions.extend(
            incomplete_answers
                .iter()
                .map(|(request, records)| (*request, "third", records.iter().collect::<Vec<_>>())),
        );
        if !codex {
            let first_answer = records.iter().position(complete).unwrap();
            corruptions.push((
                "missing-earlier-answer",
                "third",
                records
                    .iter()
                    .enumerate()
                    .filter(|(index, _)| *index != first_answer)
                    .map(|(_, record)| record)
                    .collect(),
            ));
        }
        for (request, prompt_id, kept) in corruptions {
            let text = kept
                .into_iter()
                .map(|record| serde_json::to_string(record).unwrap())
                .collect::<Vec<_>>()
                .join("\n")
                + "\n";
            std::fs::write(&file, &text).unwrap();
            refusal(&mut c, FORK_OP, boundary(&id, prompt_id, request), "fork.unreconstructable")
                .await;
            assert_eq!(hub.sessions().len(), 1, "a corrupt native prefix creates no child");
            let after = source_journal(&hub, &id);
            assert_eq!(&after[..original.len()], original.as_slice());
            // detach_child's exit notification can arrive after it returns. Only that
            // lifecycle tail is allowed; no conversation record or fork_child may be added.
            assert!(
                after[original.len()..]
                    .iter()
                    .all(|event| matches!(event.kind.as_str(), "stopped" | "exited" | "status")),
                "unexpected source events: {:?}",
                &after[original.len()..]
            );
            assert_eq!(std::fs::read_to_string(&file).unwrap(), text);
        }
        hub.shutdown_all().await;
        std::fs::remove_dir_all(root).unwrap();
    }
}
