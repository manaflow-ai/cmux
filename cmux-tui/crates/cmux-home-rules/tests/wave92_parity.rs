//! Parity and edge-case tests for Wave 92 zero-DOM bytes dispatch, order-independent `Part`
//! decoding, streaming `Tool`/`ToolInput` decoding, `time_key` ordering, and `compose::draft`
//! fast paths.

use cmux_home_rules::{call, call_json, compose, mapping};
use serde_json::{Value, json};

fn assert_bytes_matches_value(op: &str, req: &Value) {
    let bytes = serde_json::to_vec(req).expect("serialize req");
    let from_bytes: Value =
        serde_json::from_slice(&call_json(op, &bytes).expect("call_json")).expect("parse reply");
    let from_value = call(op, req).expect("call");
    assert_eq!(from_bytes, from_value, "mismatch for op {op}");
}

#[test]
fn zero_dom_bytes_dispatch_matches_value_path_across_areas() {
    assert_bytes_matches_value("ops.list", &json!({}));
    assert_bytes_matches_value("ops.classes", &json!({}));

    // Non-object & invalid JSON still produce Invalid on ops.* and typed areas
    assert!(call_json("ops.list", b"[]").is_err());
    assert!(call_json("ops.classes", b"123").is_err());
    assert!(call_json("ops.classes", b"{bad").is_err());
    assert!(call_json("inbox.sections", b"[]").is_err());
    assert!(call_json("compose.draft.state", b"null").is_err());
    assert!(call_json("dock.page_tab", b"42").is_err());

    // mapping.*
    assert_bytes_matches_value("mapping.date", &json!({"text": "2026-11-25T20:16:00.123Z"}));
    assert_bytes_matches_value("mapping.date", &json!({"text": "2026-11-25T20:16:00.5+02:30"}));
    assert_bytes_matches_value("mapping.date", &json!({"text": "not-a-date"}));
    assert_bytes_matches_value("mapping.timeKey", &json!({"time": "2026-11-25T20:16:07Z"}));
    assert_bytes_matches_value(
        "mapping.inboxOrdered",
        &json!({
            "lists": [
                [
                    {"id": "c1", "kind": "dm", "name": "A", "unread": 1, "activity_at": "2026-11-25T20:00:01Z", "pinned": false, "marked_unread": false},
                    {"id": "c2", "kind": "dm", "name": "B", "unread": 0, "activity_at": "2026-11-25T20:00:02.5Z", "pinned": true, "pin_position": 2, "marked_unread": false}
                ],
                [
                    {"id": "c3", "kind": "group", "name": "C", "unread": 0, "activity_at": "2026-11-25T20:00:01.000Z", "pinned": false, "marked_unread": false},
                    {"id": "c4", "kind": "dm", "name": "D", "unread": 0, "activity_at": "2026-11-25T20:00:01.001Z", "pinned": true, "pin_position": 1, "marked_unread": false}
                ]
            ]
        }),
    );
    assert_bytes_matches_value(
        "mapping.inboxEntrySummary",
        &json!({
            "entry": {
                "conversation": "conv_1",
                "kind": "dm",
                "title": "Chat",
                "last_seq": 10,
                "rev": 5,
                "last_at": "2026-11-25T20:00:01.250Z",
                "unread": 3,
                "mentions": 2,
                "pinned": true,
                "pin_position": 4,
                "muted": true,
                "dm_peer": "agent_codex"
            },
            "identity": {
                "participantId": "user_cloud",
                "cloudId": "acct_1",
                "localId": "p_me",
                "displayName": "Leo"
            }
        }),
    );
    assert_bytes_matches_value(
        "mapping.cloudSnapshot",
        &json!({
            "identity": {
                "participantId": "user_cloud",
                "cloudId": "acct_1",
                "localId": "p_me",
                "displayName": "Leo"
            },
            "entries": [
                {
                    "conversation": "c_entry_only",
                    "kind": "group",
                    "title": "Entry Only",
                    "last_seq": 5,
                    "rev": 2,
                    "last_at": "2026-11-25T20:00:01.000Z",
                    "unread": 1,
                    "mentions": 0,
                    "pinned": false,
                    "muted": false
                },
                {
                    "conversation": "c_with_head",
                    "kind": "group",
                    "title": "With Head",
                    "last_seq": 20,
                    "rev": 8,
                    "last_at": "2026-11-25T20:05:00.000Z",
                    "unread": 2,
                    "mentions": 1,
                    "pinned": true,
                    "pin_position": 7,
                    "muted": true
                }
            ],
            "heads": [
                {
                    "id": "c_with_head",
                    "owner": "cloud",
                    "title": "With Head",
                    "participants": [],
                    "lastSeq": 15,
                    "rev": 6,
                    "createdAt": 1700000000.0,
                    "updatedAt": 1700000000.0,
                    "readCursors": [],
                    "readCursorTimes": [],
                    "muted": false,
                    "mentionCount": 0,
                    "declaredKind": "chief"
                }
            ],
            "targets": ["c_open"],
            "created": ["c_created"],
            "removed": [],
            "directory": [],
            "inboxRev": 3
        }),
    );

    // inbox.*
    let rows = json!([
        {"id": "chief_1", "kind": "chief", "title": "Chief", "preview": "hi", "timestamp": 100.0, "unread": 1, "isPinned": false, "muted": false, "participants": []},
        {"id": "pin_1", "kind": "direct", "title": "Pinned", "preview": "yo", "timestamp": 90.0, "unread": 0, "isPinned": true, "muted": false, "participants": []},
        {"id": "inv_1", "kind": "direct", "title": "Inv", "preview": "", "timestamp": 80.0, "unread": 0, "isPinned": false, "muted": false, "participants": [{"id": "u1", "displayName": "Bob", "kind": "human", "membership": "invited", "invitedContact": "bob@example.com"}]},
        {"id": "msg_1", "kind": "group", "title": "Team", "preview": "done", "timestamp": 120.0, "unread": 2, "isPinned": false, "muted": false, "participants": []}
    ]);
    assert_bytes_matches_value("inbox.sections", &json!({"rows": rows}));
    assert_bytes_matches_value("inbox.lines", &json!({"rows": rows}));
    assert_bytes_matches_value("inbox.pending_invites", &json!({"rows": rows}));
    assert_bytes_matches_value(
        "inbox.pins_split",
        &json!({"pins": {"pinned": ["msg_1"], "unpinned": ["pin_1"], "positions": {}}, "rows": rows}),
    );
    assert_bytes_matches_value("inbox.width_constants", &json!({}));

    // compose.*
    let contacts = json!([
        {"id": "u1", "name": "Alex Rivera", "source": "agent"},
        {"id": "u2", "name": "Élodie Martin", "source": "team"},
        {"id": "u3", "name": "Sam Alexson", "source": "connection"}
    ]);
    let draft = json!({
        "tokens": [{"text": "Alex Rivera", "recipient": {"kind": "contact", "contact": {"id": "u1", "name": "Alex Rivera", "source": "agent"}}}],
        "query": "elod"
    });
    assert_bytes_matches_value(
        "compose.draft.suggestions",
        &json!({"draft": draft, "contacts": contacts, "limit": 5}),
    );
    assert_bytes_matches_value(
        "compose.draft.idleSuggestions",
        &json!({"draft": draft, "contacts": contacts, "limit": 3}),
    );
    assert_bytes_matches_value(
        "compose.draft.resolve",
        &json!({"text": "elod", "contacts": contacts}),
    );
    assert_bytes_matches_value(
        "compose.draft.existingConversation",
        &json!({
            "draft": draft,
            "rows": [
                {"id": "c_dm", "kind": "direct", "participants": [{"id": "me", "displayName": "Me"}, {"id": "u1", "displayName": "Alex"}]}
            ],
            "me": "me"
        }),
    );

    // dock.*
    assert_bytes_matches_value(
        "dock.chief_action_plan",
        &json!({
            "front": {"type": "none"},
            "chiefs": [{"conversation": "c1", "isWorking": true, "isDefault": true}]
        }),
    );
    assert_bytes_matches_value(
        "dock.chief_sidebar_menu_removals",
        &json!({"isApp": true, "isChief": true, "isTile": false}),
    );
}

#[test]
fn streaming_tool_deserialize_matches_from_value_across_edge_cases() {
    let cases = [
        json!({"name": "tell", "status": "done", "output": "ok", "started_at": 1234.5, "input": {"server": "optchat", "tool": "tell", "arguments": {"id": "w1", "message": "hi", "_meta": {"cmux": {"sender": "inner"}}, "extra": [1, 2, {"k": "v"}]}, "_meta": {"cmux": {"sender": "outer"}}}}),
        json!({"tool": "spawn", "input": null, "arguments": {"server": "optchat", "tool": "spawn", "arguments": {"tasks": ["t1", "t2"]}, "_meta": {"cmux": {"sender": "outer"}}}}),
        json!({"name": "t", "input": {"arguments": null, "id": "ignored_when_arguments_key_present"}}),
        json!({"name": "t", "input": {"id": "direct_id", "message": "direct_msg", "tasks": ["a", 123], "_meta": {"cmux": {"sender": "s"}}}}),
        json!({"name": 42, "tool": "fallback_name", "started_at": "bad", "input": "not_object"}),
        json!("not_an_object"),
        json!([1, 2, 3]),
        json!(null),
    ];
    for case in &cases {
        let bytes = serde_json::to_vec(case).expect("encode");
        let parsed: mapping::live::Tool = serde_json::from_slice(&bytes).expect("parse Tool");
        // Check against reference logic
        if let Some(fields) = case.as_object() {
            let expected_name = fields
                .get("name")
                .and_then(Value::as_str)
                .or_else(|| fields.get("tool").and_then(Value::as_str))
                .unwrap_or_default();
            let expected_input = fields
                .get("input")
                .filter(|v| !v.is_null())
                .or_else(|| fields.get("arguments").filter(|v| !v.is_null()))
                .map(mapping::live::ToolInput::from_value);
            assert_eq!(parsed.name, expected_name, "case {case}");
            assert_eq!(parsed.input, expected_input, "case {case}");
            assert_eq!(parsed.started_at, fields.get("started_at").and_then(Value::as_f64));
        } else {
            assert_eq!(parsed, mapping::live::Tool::default(), "non-object case {case}");
        }
    }
}

#[test]
fn order_independent_part_deserializer_matches_sorted_and_unsorted_json() {
    let parts = [
        r#"{"text":"hello","type":"text"}"#,
        r#"{"runs":[{"start":0,"length":2,"mention":"u1"}],"text":"@a","type":"text"}"#,
        r#"{"runs":null,"text":"ok","type":"text"}"#,
        r#"{"host":"h1","preview":"p1","session":"s1","status":"done","type":"work"}"#,
        r#"{"image":null,"site":"ex","title":"T","type":"link_preview","url":"https://ex.com"}"#,
        r#"{"text":"hello","extra":123,"type":"text"}"#,
        r#"{"text":"hello","extra":123,"type":"custom_widget"}"#,
        r#"{"fallback":"fb","kind":"pr","type":"widget"}"#,
    ];
    for raw in parts {
        let from_str: mapping::wire::Part = serde_json::from_str(raw).expect("from_str");
        let val: Value = serde_json::from_str(raw).expect("val");
        let from_val: mapping::wire::Part = serde_json::from_value(val).expect("from_value");
        assert_eq!(from_str, from_val, "part mismatch for {raw}");
    }
    // Duplicate `type` rejected on sorted-key text part too
    assert!(
        serde_json::from_str::<mapping::wire::Part>(
            r#"{"text":"a","type":"text","type":"work","session":"s","status":"ok"}"#
        )
        .is_err()
    );
}

#[test]
fn compose_draft_suggestions_and_existing_conversation_edge_cases() {
    let contacts = vec![
        compose::types::Contact {
            id: "u1".into(),
            name: "Élodie Martin".into(),
            source: compose::types::Source::Team,
        },
        compose::types::Contact {
            id: "u2".into(),
            name: "Jean-Luc Élodie".into(),
            source: compose::types::Source::Connection,
        },
        compose::types::Contact {
            id: "u3".into(),
            name: "Melodic".into(),
            source: compose::types::Source::Agent,
        },
    ];
    let draft = compose::types::Draft { tokens: Vec::new(), query: "elod".into() };
    let sugg = draft.suggestions(&contacts, 8);
    assert_eq!(sugg.len(), 3);
    assert_eq!(sugg.first().map(compose::types::Recipient::label), Some("Élodie Martin"));
    assert_eq!(sugg.get(1).map(compose::types::Recipient::label), Some("Jean-Luc Élodie"));
    assert_eq!(sugg.get(2).map(compose::types::Recipient::label), Some("Melodic"));
    assert!(draft.suggestions(&contacts, 0).is_empty());
    assert_eq!(draft.suggestions(&contacts, 1).len(), 1);
}

#[test]
fn greptile_regressions_accents_greek_sigma_unknown_parts_and_large_groups() {
    // 1. Accented query matching ASCII contact AND ASCII query matching accented contact
    let contacts = vec![
        compose::types::Contact {
            id: "u_jose".into(),
            name: "Jose Silva".into(),
            source: compose::types::Source::Team,
        },
        compose::types::Contact {
            id: "u_elodie".into(),
            name: "Élodie Martin".into(),
            source: compose::types::Source::Connection,
        },
    ];
    let accented_draft = compose::types::Draft { tokens: Vec::new(), query: "José".into() };
    let sugg = accented_draft.suggestions(&contacts, 8);
    assert_eq!(sugg.len(), 1);
    assert_eq!(sugg.first().map(compose::types::Recipient::label), Some("Jose Silva"));
    assert_eq!(
        compose::draft::resolve("José Silva", &contacts)
            .as_ref()
            .map(compose::types::Recipient::label),
        Some("Jose Silva"),
    );
    assert_eq!(
        compose::draft::resolve("José", &contacts).as_ref().map(compose::types::Recipient::label),
        Some("Jose Silva"),
    );
    assert_eq!(
        compose::draft::resolve("elodie", &contacts).as_ref().map(compose::types::Recipient::label),
        Some("Élodie Martin"),
    );

    // 2. Greek final sigma in directory::chief_named (`ΝΊΚΟΣ` matches `Νίκος`)
    let chiefs =
        vec![compose::directory::Chief { id: "chief_nikos".into(), name: "Νίκος".into() }];
    assert_eq!(compose::directory::chief_named(&chiefs, "ΝΊΚΟΣ"), Some("chief_nikos"));

    // 3. Unknown future parts with colliding field names (`image`, `title`, `host`, `runs`) decode cleanly
    for raw in [
        r#"{"image":"https://example.com/a.png","type":"image"}"#,
        r#"{"title":42,"type":"custom_card"}"#,
        r#"{"host":{"nested":true},"type":"custom_host"}"#,
        r#"{"runs":"fast","type":"custom_run"}"#,
        r#"{"site":["a","b"],"type":"custom_site"}"#,
    ] {
        let parsed: mapping::wire::Part =
            serde_json::from_str(raw).expect("unknown part must not error");
        assert!(
            matches!(parsed, mapping::wire::Part::Unknown { .. }),
            "expected Unknown for {raw}"
        );
    }

    // 4. Large group (>64 recipients) existing_conversation matching with O(1) index
    let mut tokens = Vec::new();
    let mut participants = vec![compose::types::Participant {
        id: "me".into(),
        display_name: "Me".into(),
        ..Default::default()
    }];
    for i in 0..70u64 {
        let id = format!("u_{i}");
        tokens.push(compose::types::Token {
            text: format!("User {i}"),
            recipient: Some(compose::types::Recipient::Contact {
                contact: compose::types::Contact {
                    id: id.clone(),
                    name: format!("User {i}"),
                    source: compose::types::Source::Team,
                },
            }),
        });
        participants.push(compose::types::Participant {
            id,
            display_name: format!("User {i}"),
            ..Default::default()
        });
    }
    let big_draft = compose::types::Draft { tokens, query: String::new() };
    let rows = vec![compose::types::Row {
        id: "conv_big".into(),
        kind: compose::types::RowKind::Group,
        participants,
        ..Default::default()
    }];
    assert_eq!(big_draft.existing_conversation(&rows, Some("me")), Some("conv_big"));
}
