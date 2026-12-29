use super::*;
use serde_json::json;

#[test]
fn catalog_round_trip_and_session_edits_are_independent() {
    let raw = json!([{"id":"model", "currentValue":"a", "options":[
        {"value":"a", "name":"Model A", "future":{"unicode":"λ", "null":null}},
        {"value":"b", "name":"Model B"}
    ]}]);
    let original: SharedValue = serde_json::from_value(raw.clone()).unwrap();
    let mut edited: SharedValue = serde_json::from_value(raw.clone()).unwrap();
    assert!(Arc::ptr_eq(&original.0, &edited.0));
    edited[0]["currentValue"] = json!("b");
    assert!(!Arc::ptr_eq(&original.0, &edited.0));
    assert_eq!(serde_json::to_value(&original).unwrap(), raw);
    assert_eq!(edited[0]["currentValue"], "b");
    assert_eq!(original[0]["currentValue"], "a");
    let cloned = original.clone();
    assert!(Arc::ptr_eq(&original.0, &cloned.0));
}

fn chat(id: &str) -> super::super::SessionMeta {
    let mut meta: super::super::SessionMeta = serde_json::from_value(json!({
        "schema": super::super::META_SCHEMA, "id": id, "name": id, "harness": "codex",
        "cwd": "/repo", "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap_or_else(|e| panic!("a test meta: {e}"));
    let cfg = crate::config::Config::default();
    let mut parts = crate::context_inventory::snapshot(&cfg, &meta.cwd);
    // A `String` made anew for each chat, as `agent_guidance::for_session` makes it for user skills.
    parts.push(crate::context_inventory::guidance_part(
        "The person's own skills (cmux user skills): deploy".to_owned(),
    ));
    meta.cmux_context = Some(parts);
    meta
}

fn texts(meta: &super::super::SessionMeta) -> Vec<&SharedText> {
    meta.cmux_context.iter().flatten().filter_map(|part| part.text.as_ref()).collect()
}

#[test]
fn chats_made_or_loaded_with_the_same_context_hold_its_text_once() {
    use super::super::{LocalStore, Store};
    let (first, second) = (chat("first"), chat("second"));
    let (made, other) = (texts(&first), texts(&second));
    assert_eq!(made.len(), 2);
    assert!(made.iter().zip(&other).all(|(a, b)| a.shares(b)), "made: one copy");

    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let root = home.path().join("sessions");
    let store = LocalStore::new(root.clone(), 64 * 1024)
        .unwrap_or_else(|e| panic!("open the store: {e:#}"));
    let session_json = |id: &str| {
        std::fs::read(root.join(id).join("session.json")).unwrap_or_else(|e| panic!("{e}"))
    };
    let mut written = Vec::new();
    for meta in [&first, &second] {
        store.save(meta).unwrap_or_else(|e| panic!("save: {e:#}"));
        written.push(session_json(&meta.id));
    }
    let load = |id: &str| {
        let meta = store.load(id).unwrap_or_else(|e| panic!("load: {e:#}"));
        meta.unwrap_or_else(|| panic!("no {id}"))
    };
    let (read_first, read_second) = (load("first"), load("second"));
    assert_eq!(read_first, first);
    assert_eq!(read_second, second);
    let read = texts(&read_first);
    assert!(read.iter().zip(texts(&read_second)).all(|(a, b)| a.shares(b)), "read: one copy");
    assert!(read.iter().zip(&made).all(|(a, b)| a.shares(b)), "read: the live chat's copy");

    // Written again from what was read: the same bytes.
    for (meta, before) in [&read_first, &read_second].into_iter().zip(&written) {
        store.save(meta).unwrap_or_else(|e| panic!("save: {e:#}"));
        assert_eq!(&session_json(&meta.id), before);
    }
}

#[test]
fn a_context_parts_text_reads_and_writes_as_the_string_it_was() {
    let raw = r#"{"id":"cmux-guidance","source":"cmux-guidance","label":"g","tokens":3,"included":true,"editable":false,"measurement":"estimated","channel":"user-context","text":"same words, λ \"quoted\"\n"}"#;
    let part: crate::context_inventory::ContextPart =
        serde_json::from_str(raw).unwrap_or_else(|e| panic!("read: {e}"));
    assert_eq!(part.text.as_deref(), Some("same words, λ \"quoted\"\n"));
    assert_eq!(serde_json::to_string(&part).unwrap_or_else(|e| panic!("{e}")), raw);
    let none = r#"{"id":"x","source":"harness","label":"x","tokens":0,"included":false,"editable":false,"measurement":"unavailable"}"#;
    let part: crate::context_inventory::ContextPart =
        serde_json::from_str(none).unwrap_or_else(|e| panic!("read: {e}"));
    assert!(part.text.is_none());
    assert_eq!(serde_json::to_string(&part).unwrap_or_else(|e| panic!("{e}")), none);
    // Equal texts compare equal whether or not they are one copy.
    let mut pool = Interner::<str>::default();
    let apart = SharedText::from_arc(pool.insert(Arc::from("words"), 0));
    assert_eq!(apart, SharedText::from("words".to_owned()));
    assert_ne!(apart, SharedText::from("other"));
}

#[test]
fn collisions_do_not_share_different_catalogs() {
    let mut pool = Interner::default();
    let first = pool.intern(json!({"a":1}), 0);
    let second = pool.intern(json!({"a":2}), 0);
    assert!(!Arc::ptr_eq(&first, &second));
    assert_eq!(*first, json!({"a":1}));
    assert_eq!(*second, json!({"a":2}));
}

#[test]
fn no_op_updates_keep_sharing_and_real_edits_detach() {
    let original = SharedValue::from(json!([
        {"id":"model", "currentValue":"a"},
        {"id":"mode", "currentValue":"default"}
    ]));
    let mut edited = original.clone();
    assert!(!edited.update_matching(
        |item| item["currentValue"] == "bypassPermissions",
        |item| item["currentValue"] = Value::Null,
    ));
    assert!(Arc::ptr_eq(&original.0, &edited.0));
    assert!(
        edited.update_matching(
            |item| item["id"] == "mode",
            |item| item["currentValue"] = Value::Null,
        )
    );
    assert!(!Arc::ptr_eq(&original.0, &edited.0));
    assert_eq!(original[1]["currentValue"], "default");
    assert!(edited[1]["currentValue"].is_null());
    assert_eq!(edited[0], original[0]);
}

#[test]
fn bookkeeping_is_bounded_and_does_not_retain_catalogs() {
    let mut pool = Interner::default();
    let live: Vec<_> = (0..INTERN_SLOTS * 2).map(|n| pool.intern(json!(n), n as u64)).collect();
    assert!(pool.0.len() <= INTERN_SLOTS);
    assert_eq!(*live[0], json!(0));
    let weak = Arc::downgrade(&live[0]);
    drop(live);
    assert!(weak.upgrade().is_none());
    pool.intern(Value::Null, u64::MAX);
    assert_eq!(pool.0.len(), 1);
}

#[test]
fn compact_json_round_trips_and_canonicalizes_across_serde_paths() {
    let raw = json!({
        "categories": [{"id": "system", "kind": "used", "name": "System", "tokens": 1200}],
        "skills": [{"name": "a", "tokens": 50}, {"name": "b", "tokens": 75}],
        "totalTokens": 1325,
        "maxTokens": 200_000,
    });
    let from_val = CompactJson::from(raw.clone());
    let from_json_value: CompactJson = serde_json::from_value(raw.clone()).unwrap();
    let from_pretty: CompactJson =
        serde_json::from_str(r#"{ "maxTokens": 200000, "totalTokens": 1325, "skills": [{"tokens": 50, "name": "a"}, {"tokens": 75, "name": "b"}], "categories": [{"tokens": 1200, "name": "System", "kind": "used", "id": "system"}] }"#)
            .unwrap();
    assert_eq!(from_val, from_json_value);
    assert_eq!(from_val, from_pretty);
    assert_eq!(from_val.to_value(), raw);
    assert_eq!(serde_json::to_value(&from_val).unwrap(), raw);
    let wire = serde_json::to_string(&from_val).unwrap();
    assert_eq!(wire, from_val.as_str());
    let cloned = from_val.clone();
    assert!(Arc::ptr_eq(&from_val.0, &cloned.0));
}

#[test]
fn compact_json_does_not_evict_shared_catalogs() {
    let catalog_raw = json!([{"id": "compact-json-test-catalog", "options": ["x", "y"]}]);
    let first: SharedValue = serde_json::from_value(catalog_raw.clone()).unwrap();
    // Creating more unique CompactJson payloads than INTERN_SLOTS must never touch CATALOGS.
    let kept: Vec<CompactJson> = (0..(INTERN_SLOTS + 64))
        .map(|i| {
            CompactJson::from(
                json!({"totalTokens": i, "skills": [{"name": format!("s{i}"), "tokens": i}]}),
            )
        })
        .collect();
    let second: SharedValue = serde_json::from_value(catalog_raw).unwrap();
    assert!(first.shares(&second), "CompactJson must not evict shared catalogs from CATALOGS");
    assert_eq!(kept.len(), INTERN_SLOTS + 64);
}

#[test]
fn session_meta_harness_catalogs_share_across_loaded_sessions_and_standin_check() {
    let raw = |id: &str| {
        json!({
            "schema": super::super::META_SCHEMA,
            "id": id,
            "name": id,
            "harness": "claude",
            "cwd": "/repo",
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
            "modes": {
                "currentModeId": "default",
                "availableModes": [
                    {"id": "default", "name": "Default"},
                    {"id": "plan", "name": "Plan"}
                ]
            },
            "models": {
                "currentModelId": "claude-opus",
                "availableModels": [{"modelId": "claude-opus", "name": "Opus"}]
            },
            "agentCapabilities": {"loadSession": true, "promptCapabilities": {"image": true}},
            "agentInfo": {"name": "claude-code", "version": "2.0.0"}
        })
    };
    let mut a: super::super::SessionMeta = serde_json::from_value(raw("cat-a")).unwrap();
    let mut b: super::super::SessionMeta = serde_json::from_value(raw("cat-b")).unwrap();
    assert!(a.modes.as_ref().unwrap().shares(b.modes.as_ref().unwrap()));
    assert!(a.models.as_ref().unwrap().shares(b.models.as_ref().unwrap()));
    assert!(a.agent_capabilities.as_ref().unwrap().shares(b.agent_capabilities.as_ref().unwrap()));
    assert!(a.agent_info.as_ref().unwrap().shares(b.agent_info.as_ref().unwrap()));

    // Stand-in mode check on restore must not detach SharedValue when no stand-in is needed.
    crate::hub::permission_modes::augment_shared_standin_modes("claude", a.modes.as_mut().unwrap());
    crate::hub::permission_modes::augment_shared_standin_modes("claude", b.modes.as_mut().unwrap());
    assert!(
        a.modes.as_ref().unwrap().shares(b.modes.as_ref().unwrap()),
        "stand-in check must preserve SharedValue sharing when no augmentation is needed"
    );

    // When augmentation IS needed (older Antigravity session), re-interning keeps both shared.
    let ag = json!({"currentModeId": "auto", "availableModes": [{"id": "auto", "name": "Auto"}]});
    let mut ag_a: SharedValue = serde_json::from_value(ag.clone()).unwrap();
    let mut ag_b: SharedValue = serde_json::from_value(ag).unwrap();
    crate::hub::permission_modes::augment_shared_standin_modes("antigravity", &mut ag_a);
    crate::hub::permission_modes::augment_shared_standin_modes("antigravity", &mut ag_b);
    assert!(ag_a.shares(&ag_b), "augmented stand-in modes must re-intern and stay shared");
}

#[test]
fn available_commands_use_interned_compact_json_without_evicting_shared_catalogs() {
    let payload = json!({
        "sessionUpdate": "available_commands_update",
        "availableCommands": [
            {"name": "compact", "description": "Compact context"},
            {"name": "review", "description": "Review changes"}
        ]
    });
    let make_meta = |id: &str| {
        json!({
            "schema": super::super::META_SCHEMA,
            "id": id,
            "name": id,
            "harness": "claude",
            "cwd": "/repo",
            "status": "idle",
            "createdAt": 1,
            "updatedAt": 1,
            "availableCommands": payload,
        })
    };
    let a: super::super::SessionMeta = serde_json::from_value(make_meta("ac-a")).unwrap();
    let b: super::super::SessionMeta = serde_json::from_value(make_meta("ac-b")).unwrap();
    let ac_a = a.available_commands.as_ref().unwrap();
    let ac_b = b.available_commands.as_ref().unwrap();
    assert!(ac_a.shares(ac_b), "identical availableCommands must share one CompactJson buffer");
    assert_eq!(ac_a.to_value(), payload);

    // Pretty-printed JSON and explicit null both deserialize cleanly.
    let pretty_json = serde_json::to_string_pretty(&make_meta("ac-pretty")).unwrap();
    let pretty: super::super::SessionMeta = serde_json::from_str(&pretty_json).unwrap();
    assert!(
        pretty.available_commands.as_ref().unwrap().shares(ac_a),
        "pretty-printed legacy availableCommands should canonicalize and share"
    );
    let mut null_meta = make_meta("ac-null");
    null_meta["availableCommands"] = Value::Null;
    let parsed_null: super::super::SessionMeta = serde_json::from_value(null_meta).unwrap();
    assert!(parsed_null.available_commands.is_none());

    // Filling COMPACT_CATALOGS past INTERN_SLOTS must never evict CATALOGS entries.
    let catalog = json!([{"id": "isolated-from-compact-catalogs"}]);
    let shared_before: SharedValue = serde_json::from_value(catalog.clone()).unwrap();
    let _flood: Vec<CompactJson> =
        (0..(INTERN_SLOTS + 64)).map(|i| CompactJson::intern_value(&json!({"cmd": i}))).collect();
    let shared_after: SharedValue = serde_json::from_value(catalog).unwrap();
    assert!(
        shared_before.shares(&shared_after),
        "COMPACT_CATALOGS must stay isolated from CATALOGS"
    );
}
