use super::*;
use crate::frame_hints::{
    json_encoded_len, origin_state_str, parse_delta_envelope, parse_ops_slice, sid_hint,
    sid_seq_hint,
};
use crate::wire::ListKey;
use acpmux_list_types::{OriginState, Summary};
use serde_json::{Value, json};

fn reference_row_key(value: &Value) -> Option<ListKey> {
    Some(ListKey {
        last_activity: value.get("lastActivity")?.as_u64()?,
        chat_id: value.get("chatId").or_else(|| value.get("sessionId"))?.as_str()?.to_owned(),
        origin: value.get("origin").and_then(Value::as_str).unwrap_or("local").to_owned(),
        past: false,
    })
}

fn reference_is_live(value: &Value) -> bool {
    value.get("state").and_then(Value::as_str).is_none_or(acpmux_list_types::is_live_state)
}

#[test]
fn extract_row_meta_matches_value_on_values_and_summaries() -> Result<(), String> {
    let cases = vec![
        json!({"chatId": "c1", "lastActivity": 100, "origin": "peer-a", "state": "idle"}),
        json!({"sessionId": "s1", "lastActivity": 200, "state": "closed"}),
        json!({"sessionId": "s2", "chatId": "c2", "lastActivity": 300, "origin": null}),
        json!({"chatId": 123, "lastActivity": -5, "origin": 99, "state": 42}),
        json!({"nested": {"chatId": "inner", "lastActivity": 999}, "arr": [1, 2, 3]}),
        json!(null),
        json!([1, "two", {"chatId": "arr"}]),
    ];
    for value in &cases {
        let meta = extract_row_meta(value).ok_or_else(|| "extract failed".to_owned())?;
        assert_eq!(meta.is_live(), reference_is_live(value));
        let expected_origin = value.get("origin").and_then(Value::as_str).unwrap_or("local");
        assert_eq!(meta.origin(), expected_origin);
        let expected_chat =
            value.get("chatId").or_else(|| value.get("sessionId")).and_then(Value::as_str);
        assert_eq!(meta.chat_id(), expected_chat);
        assert_eq!(meta.into_list_key(), reference_row_key(value));
    }

    let mut summary = Summary::new("chat-42");
    summary.origin = "remote-1".to_owned();
    summary.last_activity = 9_876_543;
    summary.state = "closed".to_owned();
    let meta = extract_row_meta(&summary).ok_or_else(|| "summary extract failed".to_owned())?;
    assert!(!meta.is_live());
    assert_eq!(meta.origin(), "remote-1");
    assert_eq!(meta.chat_id(), Some("chat-42"));
    assert_eq!(
        meta.into_list_key(),
        Some(ListKey {
            last_activity: 9_876_543,
            chat_id: "chat-42".to_owned(),
            origin: "remote-1".to_owned(),
            past: false,
        })
    );
    Ok(())
}

#[test]
fn json_encoded_len_matches_to_vec_len() -> Result<(), String> {
    let samples = vec![
        json!({}),
        json!({"batch": 7, "changes": [{"kind": "on", "sid": "s1"}]}),
        json!({"unicode": "hello \u{1f680} \"quoted\" \\ slash", "n": [0, 1, 2, 3]}),
    ];
    for sample in &samples {
        let vec = serde_json::to_vec(sample).map_err(|err| err.to_string())?;
        let len = json_encoded_len(sample).map_err(|err| err.to_string())?;
        assert_eq!(len, vec.len());
    }
    Ok(())
}

#[test]
fn sid_and_seq_hints_handle_normal_escaped_and_non_string_values() -> Result<(), String> {
    assert_eq!(sid_hint(br#"{"sid":"s-1","rows":[1,2,3]}"#).as_deref(), Some("s-1"));
    assert_eq!(sid_hint(br#"{"sid":"s\"1","rows":[]}"#).as_deref(), Some("s\"1"));
    assert_eq!(sid_hint(br#"{"sid":123}"#), None);
    assert_eq!(sid_hint(br#"not json"#), None);

    let (sid, seq) = sid_seq_hint(br#"{"sid":"sub-9","seq":42,"extra":{"nested":true}}"#)
        .ok_or_else(|| "expected hint".to_owned())?;
    assert_eq!(sid.as_deref(), Some("sub-9"));
    assert_eq!(seq, Some(42));

    let (sid, seq) =
        sid_seq_hint(br#"{"sid":"sub-9","seq":-1}"#).ok_or_else(|| "expected hint".to_owned())?;
    assert_eq!(sid.as_deref(), Some("sub-9"));
    assert_eq!(seq, None);
    Ok(())
}

#[test]
fn origin_state_str_matches_debug_lowercase() {
    for state in
        [OriginState::Connected, OriginState::Down, OriginState::Stale, OriginState::Removed]
    {
        assert_eq!(origin_state_str(state), format!("{state:?}").to_lowercase());
    }
}

#[test]
fn parse_delta_envelope_distinguishes_object_non_object_and_invalid_json() -> Result<(), String> {
    let valid = parse_delta_envelope(br#"{"sid":"s1","replay":"end","ops":[{"seq":1}]}"#)
        .map_err(|()| "expected ok".to_owned())?
        .ok_or_else(|| "expected object".to_owned())?;
    assert_eq!(valid.sid.as_ref(), "s1");
    assert_eq!(valid.replay.as_deref(), Some("end"));
    let ops = valid.ops.and_then(parse_ops_slice).ok_or_else(|| "expected ops".to_owned())?;
    assert_eq!(ops.len(), 1);

    let non_obj = parse_delta_envelope(b"123").map_err(|()| "expected ok".to_owned())?;
    assert!(non_obj.is_none());

    assert!(parse_delta_envelope(b"{broken").is_err());
    Ok(())
}

#[test]
fn ffi_change_bytes_preserves_wire_shapes_for_all_variants() -> Result<(), String> {
    use crate::Change;
    use crate::ffi_wire::change_bytes;
    use crate::wire::{Cursor, Origin, PageResult, Window};

    let sample_row = json!({"chatId": "c1", "origin": "local", "lastActivity": 10});
    let cases: Vec<(Change<Value>, Value)> = vec![
        (
            Change::Window(Window {
                sid: "s1".into(),
                cursor: 5,
                edition: 2,
                rows: vec![sample_row.clone()],
                origins: Vec::new(),
                has_before: false,
                has_after: false,
                before_key: None,
                after_key: None,
            }),
            json!({
                "sid": "s1",
                "cursor": 5,
                "edition": 2,
                "rows": [sample_row],
                "origins": [],
                "hasBefore": false,
                "hasAfter": false,
            }),
        ),
        (
            Change::Page(PageResult {
                sid: "s1".into(),
                rows: vec![sample_row.clone()],
                has_before: false,
                has_after: false,
                cold_unread: false,
                deeper: Vec::new(),
                before_key: None,
                after_key: None,
                missing: Vec::new(),
                unknown: Vec::new(),
                rest: Vec::new(),
            }),
            json!({
                "kind": "page",
                "page": {
                    "sid": "s1",
                    "rows": [sample_row],
                    "hasBefore": false,
                    "hasAfter": false,
                    "beforeKey": null,
                    "afterKey": null,
                }
            }),
        ),
        (
            Change::Summary { sid: "s1".into(), seq: 7, summary: sample_row.clone(), replay: true },
            json!({"kind": "summary", "sid": "s1", "seq": 7, "summary": sample_row, "replay": true}),
        ),
        (
            Change::Left { sid: "s1".into(), seq: 8, summary: sample_row, replay: false },
            json!({"kind": "left", "sid": "s1", "seq": 8, "summary": {"chatId": "c1", "origin": "local", "lastActivity": 10}, "replay": false}),
        ),
        (
            Change::Gone {
                sid: "s1".into(),
                seq: 9,
                origin: "local".into(),
                chat_id: "c1".into(),
                why: Some("removed".into()),
                replay: false,
            },
            json!({"kind": "gone", "sid": "s1", "seq": 9, "origin": "local", "chatId": "c1", "why": "removed", "replay": false}),
        ),
        (
            Change::Origin {
                sid: "s1".into(),
                seq: 10,
                origin: Origin {
                    id: "peer".into(),
                    state: OriginState::Stale,
                    since: 123,
                    extra: None,
                },
                replay: false,
            },
            json!({"kind": "origin", "sid": "s1", "seq": 10, "origin": {"id": "peer", "state": "stale", "since": 123}, "replay": false}),
        ),
        (
            Change::Queue { sid: "s1".into(), seq: 11, bytes: 128, replay: false },
            json!({"kind": "queue", "sid": "s1", "seq": 11, "bytes": 128, "replay": false}),
        ),
        (
            Change::ResumeEnd { sid: "s1".into(), cursor: Cursor(12) },
            json!({"kind": "resumeEnd", "sid": "s1", "cursor": 12}),
        ),
        (Change::Unconfirmed { sid: "s1".into() }, json!({"kind": "unconfirmed", "sid": "s1"})),
        (
            Change::Whole { sid: "s1".into(), cursor: Cursor(13) },
            json!({"kind": "whole", "sid": "s1", "cursor": 13}),
        ),
        (
            Change::Dropped {
                sid: "s1".into(),
                cursor: Some(Cursor(14)),
                new_sid: Some("s2".into()),
            },
            json!({"kind": "dropped", "sid": "s1", "cursor": 14, "newSid": "s2"}),
        ),
        (
            Change::Error {
                method: "page".into(),
                sid: Some("s1".into()),
                id: None,
                code: "bad".into(),
            },
            json!({"kind": "error", "method": "page", "sid": "s1", "id": null, "code": "bad"}),
        ),
        (Change::Fallback(vec![1, 2, 3]), json!({"kind": "fallback", "bytes": [1, 2, 3]})),
    ];
    for (change, expected) in cases {
        let bytes = change_bytes(change).map_err(|err| err.to_string())?;
        let actual: Value = serde_json::from_slice(&bytes).map_err(|err| err.to_string())?;
        assert_eq!(actual, expected);
    }
    Ok(())
}

#[test]
fn extract_row_meta_and_mirror_walk_support_raw_json_rows() -> Result<(), String> {
    use crate::wire::{Frame, FrameKind, RawJson, Sub};
    use crate::{Change, Client};
    use serde_json::value::RawValue;

    let raw_obj = RawValue::from_string(
        r#"{"chatId":"raw-1","lastActivity":500,"origin":"peer-r","state":"closed","extra":{"k":1}}"#
            .to_owned(),
    )
    .map_err(|err| err.to_string())?;
    let meta = extract_row_meta(&raw_obj).ok_or_else(|| "raw extract failed".to_owned())?;
    assert!(!meta.is_live());
    assert_eq!(meta.origin(), "peer-r");
    assert_eq!(meta.chat_id(), Some("raw-1"));
    assert_eq!(
        meta.into_list_key(),
        Some(ListKey {
            last_activity: 500,
            chat_id: "raw-1".to_owned(),
            origin: "peer-r".to_owned(),
            past: false,
        })
    );

    let raw_json: RawJson =
        serde_json::from_str(r#"{"sessionId":"sess-2","lastActivity":777,"state":"idle"}"#)
            .map_err(|err| err.to_string())?;
    let meta = extract_row_meta(&raw_json).ok_or_else(|| "raw_json extract failed".to_owned())?;
    assert!(meta.is_live());
    assert_eq!(meta.origin(), "local");
    assert_eq!(meta.chat_id(), Some("sess-2"));
    assert_eq!(
        meta.into_list_key(),
        Some(ListKey {
            last_activity: 777,
            chat_id: "sess-2".to_owned(),
            origin: "local".to_owned(),
            past: false,
        })
    );

    // Regression: mirror walk with Client<RawJson> and saved held keys must mark returned rows
    // as seen instead of emitting false Gone { why: "missed" }.
    let held_key = ListKey {
        last_activity: 100,
        chat_id: "held-chat".to_owned(),
        origin: "local".to_owned(),
        past: false,
    };
    let mut client = Client::<RawJson>::connected_v2();
    let sub: Sub = serde_json::from_value(json!({
        "sid": "m1",
        "stream": "list",
        "view": "all",
        "window": 10
    }))
    .map_err(|err| err.to_string())?;
    let sid =
        client.subscribe_mirror(sub, vec![held_key], true).map_err(|err| format!("{err:?}"))?;
    let _ = client.take_send();

    let window_frame = Frame::json(
        FrameKind::Window,
        &json!({
            "sid": sid,
            "cursor": 1,
            "edition": 1,
            "rows": [],
            "origins": [{"id": "local", "state": "connected", "since": 1}],
            "hasBefore": false,
            "hasAfter": true,
            "afterKey": {"lastActivity": 200, "chatId": "head", "origin": "local"}
        }),
    )
    .map_err(|err| format!("{err:?}"))?
    .encode();
    client.received(&window_frame);
    while client.next_change().is_some() {}
    while client.take_send().is_some() {}

    let page_frame = Frame::json(
        FrameKind::Page,
        &json!({
            "sid": sid,
            "rows": [
                {"chatId": "held-chat", "lastActivity": 100, "origin": "local", "state": "idle"}
            ],
            "hasBefore": false,
            "hasAfter": false
        }),
    )
    .map_err(|err| format!("{err:?}"))?
    .encode();
    client.received(&page_frame);

    let mut saw_summary = false;
    while let Some(change) = client.next_change() {
        match change {
            Change::Summary { .. } => saw_summary = true,
            Change::Gone { chat_id, why, .. } => {
                return Err(format!("unexpected Gone for {chat_id} ({why:?})"));
            }
            _ => {}
        }
    }
    assert!(saw_summary, "expected mirror walk Summary for RawJson row");
    Ok(())
}
