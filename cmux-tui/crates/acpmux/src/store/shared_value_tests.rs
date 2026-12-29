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
    assert!(from_val.shares(&cloned));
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

#[test]
fn session_meta_compact_json_fields_intern_isolate_and_round_trip() {
    let usage =
        json!({"used": 49_389, "size": 200_000, "_meta": {"acpmux": {"cacheExpiresAt": 99_000}}});
    let usage_limits = json!({
        "plan": "max",
        "windows": [
            {"id": "five_hour", "usedPercent": 42.5, "resetsAt": 1_735_300_000},
            {"id": "seven_day", "usedPercent": 15.0, "resetsAt": 1_735_800_000}
        ]
    });
    let permission_rules = json!({"autoApprove": ["read", "grep"], "default": "ask"});
    let moved_to = json!({"host": "peer-a", "sessionId": "s-remote"});
    let last_turn = json!({
        "turnId": "turn-1",
        "status": "failed",
        "errorCode": "claude_cloud_token_rejected",
        "endedAt": 123_456,
        "turnCount": 7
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
            "usage": usage,
            "usageLimits": usage_limits,
            "permissionRules": permission_rules,
            "movedTo": moved_to,
            "lastTurn": last_turn,
        })
    };

    let a: super::super::SessionMeta = serde_json::from_value(make_meta("cm-a")).unwrap();
    let b: super::super::SessionMeta = serde_json::from_value(make_meta("cm-b")).unwrap();

    // Shared metadata fields must deduplicate across sessions.
    assert!(a.usage_limits.as_ref().unwrap().shares(b.usage_limits.as_ref().unwrap()));
    assert!(a.permission_rules.as_ref().unwrap().shares(b.permission_rules.as_ref().unwrap()));
    assert_eq!(a.usage.as_ref().unwrap().to_value(), usage);
    assert_eq!(a.usage_limits.as_ref().unwrap().to_value(), usage_limits);
    assert_eq!(a.permission_rules.as_ref().unwrap().to_value(), permission_rules);
    assert_eq!(a.moved_to.as_ref().unwrap().to_value(), moved_to);
    assert_eq!(a.last_turn.as_ref().unwrap().to_value(), last_turn);

    // Pretty-printed legacy JSON canonicalizes and still shares interned fields.
    let pretty_str = serde_json::to_string_pretty(&make_meta("cm-pretty")).unwrap();
    let pretty: super::super::SessionMeta = serde_json::from_str(&pretty_str).unwrap();
    assert!(pretty.usage_limits.as_ref().unwrap().shares(a.usage_limits.as_ref().unwrap()));
    assert!(pretty.permission_rules.as_ref().unwrap().shares(a.permission_rules.as_ref().unwrap()));
    assert_eq!(pretty.usage, a.usage);
    assert_eq!(pretty.last_turn, a.last_turn);
    assert_eq!(pretty.moved_to, a.moved_to);

    // Inline whitespace outside strings (e.g. `{"status": "ok"}`) canonicalizes too.
    let spaced_str = r#"{"schema":"acpmux.session.v1","id":"cm-s","name":"cm-s","harness":"claude","cwd":"/repo","status":"idle","createdAt":1,"updatedAt":1,"lastTurn":{"status": "ok", "endedAt": 9}}"#;
    let spaced: super::super::SessionMeta = serde_json::from_str(spaced_str).unwrap();
    assert_eq!(spaced.last_turn, Some(CompactJson::from(json!({"endedAt": 9, "status": "ok"}))));

    // Explicit nulls deserialize to None and wire serialization preserves `"usage":null`.
    let mut null_meta = make_meta("cm-null");
    for k in ["usage", "usageLimits", "permissionRules", "movedTo", "lastTurn"] {
        null_meta[k] = Value::Null;
    }
    let parsed_null: super::super::SessionMeta = serde_json::from_value(null_meta).unwrap();
    assert!(parsed_null.usage.is_none());
    assert!(parsed_null.usage_limits.is_none());
    assert!(parsed_null.permission_rules.is_none());
    assert!(parsed_null.moved_to.is_none());
    assert!(parsed_null.last_turn.is_none());
    let reencoded = serde_json::to_value(&parsed_null).unwrap();
    assert!(reencoded.get("usage") == Some(&Value::Null));
    assert!(reencoded.get("usageLimits").is_none());

    // Flooding COMPACT_META past INTERN_SLOTS must never evict COMPACT_CATALOGS or CATALOGS.
    let cmd_catalog = CompactJson::intern_value(&json!({"cmd": "keep-catalog-isolated"}));
    let shared_catalog: SharedValue =
        serde_json::from_value(json!([{"id": "keep-shared-isolated"}])).unwrap();
    let _flood: Vec<CompactJson> = (0..(CompactJson::intern_slots() + 64))
        .map(|i| CompactJson::intern_meta_value(&json!({"window": i})))
        .collect();
    assert!(
        cmd_catalog.shares(&CompactJson::intern_value(&json!({"cmd": "keep-catalog-isolated"}))),
        "COMPACT_META must stay isolated from COMPACT_CATALOGS"
    );
    assert!(
        shared_catalog.shares(
            &serde_json::from_value::<SharedValue>(json!([{"id": "keep-shared-isolated"}]))
                .unwrap()
        ),
        "COMPACT_META must stay isolated from CATALOGS"
    );
}

#[test]
fn compact_json_scalar_field_readers_handle_types_escapes_and_edge_cases() {
    let payload = CompactJson::from(json!({
        "used": 42_000,
        "size": 200_000,
        "status": "failed",
        "quoted": "hello \"world\" with spaces",
        "neg": -5,
        "nullField": null,
        "nested": {"status": "completed", "used": 1}
    }));
    assert_eq!(payload.get_u64("used"), Some(42_000));
    assert_eq!(payload.get_u64("size"), Some(200_000));
    assert_eq!(payload.get_u64("neg"), None);
    assert_eq!(payload.get_u64("status"), None);
    assert_eq!(payload.get_u64("nullField"), None);
    assert_eq!(payload.get_u64("missing"), None);

    assert!(payload.get_str_eq("status", "failed"));
    assert!(!payload.get_str_eq("status", "completed"));
    assert!(payload.get_str_eq("quoted", "hello \"world\" with spaces"));
    assert!(!payload.get_str_eq("used", "42000"));
    assert!(!payload.get_str_eq("nullField", "null"));
    assert!(!payload.get_str_eq("missing", ""));

    assert_eq!(payload.get_str("status").as_deref(), Some("failed"));
    assert_eq!(payload.get_str("quoted").as_deref(), Some("hello \"world\" with spaces"));
    assert_eq!(payload.get_str("used"), None);
    assert_eq!(payload.get_str("nullField"), None);
    assert_eq!(payload.get_str("missing"), None);

    let non_obj = CompactJson::from(json!([1, 2, 3]));
    assert_eq!(non_obj.get_u64("used"), None);
    assert!(!non_obj.get_str_eq("status", "failed"));
    assert_eq!(non_obj.get_str("status"), None);
}

#[test]
fn compact_json_canonicalizes_unsorted_and_duplicate_keys_and_readers_use_last_wins() {
    // Unsorted compact keys (top-level and nested) must canonicalize and intern-share identically.
    let unsorted = r#"{"schema":"acpmux.session.v1","id":"u1","name":"u1","harness":"claude","cwd":"/repo","status":"idle","createdAt":1,"updatedAt":1,"usageLimits":{"windows":[{"usedPercent":50,"id":"five_hour"}],"plan":"max"},"lastTurn":{"status":"failed","endedAt":42}}"#;
    let sorted = r#"{"schema":"acpmux.session.v1","id":"u2","name":"u2","harness":"claude","cwd":"/repo","status":"idle","createdAt":1,"updatedAt":1,"usageLimits":{"plan":"max","windows":[{"id":"five_hour","usedPercent":50}]},"lastTurn":{"endedAt":42,"status":"failed"}}"#;
    let m_unsorted: super::super::SessionMeta = serde_json::from_str(unsorted).unwrap();
    let m_sorted: super::super::SessionMeta = serde_json::from_str(sorted).unwrap();
    assert_eq!(m_unsorted.last_turn, m_sorted.last_turn);
    assert!(
        m_unsorted.usage_limits.as_ref().unwrap().shares(m_sorted.usage_limits.as_ref().unwrap()),
        "unsorted compact JSON must canonicalize and share in COMPACT_META"
    );

    // Duplicate keys in raw disk JSON must canonicalize with last-wins parity.
    let dup = r#"{"schema":"acpmux.session.v1","id":"d1","name":"d1","harness":"claude","cwd":"/repo","status":"idle","createdAt":1,"updatedAt":1,"lastTurn":{"status":"failed","status":"completed","endedAt":10,"endedAt":20}}"#;
    let m_dup: super::super::SessionMeta = serde_json::from_str(dup).unwrap();
    assert_eq!(
        m_dup.last_turn,
        Some(CompactJson::from(json!({"endedAt": 20, "status": "completed"})))
    );

    // Direct scalar readers also enforce last-wins even on uncanonical raw JSON.
    let raw_dup = CompactJson::from_raw_for_test(
        r#"{"used":1,"used":2,"status":"failed","status":"completed","mixed":10,"mixed":"nope","tag":"a","tag":null}"#,
    );
    assert_eq!(raw_dup.get_u64("used"), Some(2));
    assert!(raw_dup.get_str_eq("status", "completed"));
    assert!(!raw_dup.get_str_eq("status", "failed"));
    assert_eq!(raw_dup.get_str("status").as_deref(), Some("completed"));
    assert_eq!(raw_dup.get_u64("mixed"), None);
    assert_eq!(raw_dup.get_str("tag"), None);
    assert!(!raw_dup.get_str_eq("tag", "a"));
}

#[test]
fn compact_json_canonicalizes_non_canonical_escapes_and_numbers() {
    // Non-canonical string escapes (`\/`, `\u0061`), escaped keys, scientific notation,
    // trailing fractional zeros, and integer `-0` must canonicalize identically to `Value`.
    let cases = [
        (r#"{"a":"\/","b":"\u0061"}"#, json!({"a": "/", "b": "a"})),
        (r#"{"\u0073tatus":"failed"}"#, json!({"status": "failed"})),
        (r#"{"n":1e2,"z":-0,"f":1.50}"#, json!({"f": 1.5, "n": 100.0, "z": -0.0})),
        (r#"{"ok":true,"no":false,"f":100.0}"#, json!({"f": 100.0, "no": false, "ok": true})),
    ];
    for (raw, expected) in cases {
        let parsed: CompactJson = serde_json::from_str(raw).unwrap();
        let canonical = CompactJson::from_value(&expected);
        assert_eq!(parsed, canonical, "canonicalization parity for {raw}");
        assert_eq!(parsed.as_str(), canonical.as_str(), "exact bytes for {raw}");
    }
}

#[test]
fn compact_json_canonicalizes_non_canonical_floats_and_overflow_ints() {
    for raw in [
        r#"{"cost":0.000001}"#,
        r#"{"cost":0.0000001}"#,
        r#"{"big":10000000000000000.0}"#,
        r#"{"rounded":1.0000000000000000001}"#,
        r#"{"rounded":0.3000000000000000444}"#,
        r#"{"u64_over":18446744073709551616}"#,
        r#"{"i64_under":-9223372036854775809}"#,
        r#"{"neg_zero":-0}"#,
        r#"{"canon_sci":1e-6}"#,
        r#"{"canon_neg_zero":-0.0}"#,
    ] {
        let cj: CompactJson = serde_json::from_str(raw).unwrap();
        let val: Value = serde_json::from_str(raw).unwrap();
        let expected = serde_json::to_string(&val).unwrap();
        assert_eq!(cj.as_str(), expected, "mismatch for {raw}");
    }
    let huge = format!("{{\"x\":{}}}", "9".repeat(400));
    assert!(serde_json::from_str::<CompactJson>(&huge).is_err());
}
