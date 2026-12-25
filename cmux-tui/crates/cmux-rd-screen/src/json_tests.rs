use serde_json::{Value, json};

use super::*;

fn call(operation: &str, request: Value) -> Value {
    respond(operation, request.to_string().as_bytes()).expect("answers")
}

#[test]
fn unknown_ops_and_bad_json_give_no_answer() {
    assert!(handles("screen_demand_report"));
    assert!(!handles("window_close"));
    assert_eq!(
        respond("screen_nope", b"{}"),
        Err(JsonError::UnknownOperation("screen_nope".into()))
    );
    assert!(matches!(respond("screen_demand_report", b"not json"), Err(JsonError::Invalid(_))));
    assert!(matches!(
        respond("screen_cursor_shape", br#"{"png": "%%", "hotspotX": 0, "hotspotY": 0}"#),
        Err(JsonError::Invalid(_))
    ));
}

#[test]
fn the_demand_round_trips_its_state() {
    let first = call(
        "screen_demand_report",
        json!({"longEdge": 1179, "displayLongEdge": 3456, "now": 0.0}),
    );
    assert_eq!(first["changed"], false);
    let second = call(
        "screen_demand_report",
        json!({"demand": first["demand"], "longEdge": 1179, "displayLongEdge": 3456, "now": 6.0}),
    );
    assert_eq!(second["changed"], true);
    assert_eq!(second["demand"]["cap"], 1280);
    let fit = call(
        "screen_demand_fit",
        json!({"size": {"w": 3456.0, "h": 2234.0}, "cap": 1280, "demand": 1280, "quality": "auto", "scales": false}),
    );
    assert_eq!(fit["size"], json!({"w": 1280.0, "h": 828.0}));
    assert_eq!(fit["captureCap"], Value::Null);
}

#[cfg(feature = "ticket")]
#[test]
fn a_bad_ticket_answers_swifts_error() {
    let answer =
        call("screen_ticket_open", json!({"jws": "nope", "signalUrl": "wss://hub.example/s"}));
    assert_eq!(
        answer["error"],
        ticket::TicketError::BadTicket("not a compact JWS".into()).to_string()
    );
    let bye = call("screen_ticket_outbound", json!({"signal": {"type": "bye"}}));
    assert_eq!(bye["text"], "{\"type\":\"bye\"}");
}

#[test]
fn the_focus_tick_answers_both_outcomes() {
    let sample = json!({"geometry": {"display": {"x": 0.0, "y": 0.0, "w": 100.0, "h": 50.0}, "pixels": {"w": 200.0, "h": 100.0}},
                        "pointer": {"x": 10.0, "y": 10.0}});
    let tick = call("screen_focus_tick", json!({"sample": sample, "nowUs": 1}));
    let messages = tick["messages"].as_array().unwrap();
    assert!(messages.iter().any(|m| m.as_str().unwrap().contains("\"kind\":\"pointer\"")));
    // After a refusal everything goes again; after a send, an unchanged pointer does not.
    let again = call(
        "screen_focus_tick",
        json!({"producer": tick["failed"], "sample": sample, "nowUs": 2}),
    );
    assert_eq!(again["messages"].as_array().unwrap().len(), messages.len());
    let quiet =
        call("screen_focus_tick", json!({"producer": tick["sent"], "sample": sample, "nowUs": 2}));
    assert!(
        quiet["messages"]
            .as_array()
            .unwrap()
            .iter()
            .all(|m| !m.as_str().unwrap().contains("pointer"))
    );
    let damage = call(
        "screen_focus_damage",
        json!({"producer": tick["sent"], "geometry": sample["geometry"], "rects": [{"x": 0.0, "y": 0.0, "w": 10.0, "h": 10.0}],
               "captured": {"w": 200.0, "h": 100.0}}),
    );
    assert!(damage["producer"].is_object());
}

#[test]
fn the_cursor_delivery_retries_a_refused_shape() {
    let caps = call("screen_cursor_caps", json!({"t": "caps", "s": "telepointers,cursor-shape"}));
    assert_eq!(caps, json!({"pointers": true, "shapes": true}));
    let id = call(
        "screen_cursor_shape",
        json!({"png": "iVBORw==", "hotspotX": 5.0, "hotspotY": 5.0}),
    )["id"]
        .clone();
    let shape = json!({"id": id, "png": "iVBORw==", "w": 0.02, "h": 0.04, "hx": 0.2, "hy": 0.125, "pw": 28.0, "ph": 40.0});
    assert_eq!(call("screen_cursor_drawable", shape.clone())["drawable"], true);
    let display = json!({"x": 0.0, "y": 0.0, "w": 1512.0, "h": 982.0});
    let prepared = call("screen_cursor_prepare", json!({"read": shape, "display": display}));
    assert!(prepared["text"].as_str().unwrap().contains("\"t\":\"cursor\""));
    let refused =
        call("screen_cursor_finish", json!({"delivery": prepared["delivery"], "delivered": false}));
    assert_eq!(refused["shape"], Value::Null);
    let retry =
        call("screen_cursor_prepare", json!({"delivery": refused["delivery"], "display": display}));
    assert_eq!(retry["text"], prepared["text"]);
    let taken =
        call("screen_cursor_finish", json!({"delivery": retry["delivery"], "delivered": true}));
    assert_eq!(taken["shape"], id);
}

#[test]
fn the_quality_encoding_answers_rate_and_sender_parameters() {
    let auto = call(
        "screen_quality_encoding",
        json!({"quality": "auto", "sourceWidth": 3456, "sourceHeight": 2234, "hostMaximum": 120, "viewerMaximum": 120}),
    );
    assert_eq!(auto["frameRate"], 120);
    assert_eq!(auto["encoding"]["degradation"], "maintainResolution");
    assert_eq!(auto["encoding"]["maxBitrate"], 24_000_000);
    assert_eq!(auto["encoding"]["minBitrate"], Value::Null);
    assert_eq!(auto["encoding"]["maxFramerate"], 120);
    assert!(auto["encoding"]["scaleDown"].as_f64().unwrap() > 1.5);
    // The viewer's answer() before any size is known.
    let unknown = call("screen_quality_encoding", json!({"quality": "auto"}));
    assert_eq!(unknown["frameRate"], 60);
    assert_eq!(unknown["encoding"]["maxBitrate"], 12_000_000);
    assert_eq!(unknown["encoding"]["scaleDown"], 1.0);
    let low = call("screen_quality_encoding", json!({"quality": "low", "sourceHeight": 1440}));
    assert_eq!(low["frameRate"], 30);
    assert_eq!(low["encoding"]["degradation"], "disabled");
    assert_eq!(low["encoding"]["minBitrate"], 1_500_000);
    assert_eq!(low["encoding"]["scaleDown"], 2.0);
}

#[test]
fn stream_ops_route_through_respond() {
    assert!(handles("screen_stream_settings"));
    let settings = call("screen_stream_settings", json!({"quality": "low", "sourceHeight": 1440}));
    assert_eq!(settings["maxBitrate"], 1_500_000);
    assert_eq!(settings["scaleDown"], 2.0);
    assert_eq!(
        call("screen_stream_fit", json!({"width": 3456, "height": 2234, "cap": 1280})),
        json!({"width": 1280.0, "height": 828.0})
    );
    assert_eq!(
        respond("screen_stream_nope", b"{}"),
        Err(JsonError::UnknownOperation("screen_stream_nope".into()))
    );
    assert!(matches!(
        respond("screen_stream_settings", br#"{"quality": "ultra"}"#),
        Err(JsonError::Invalid(_))
    ));
    // The request itself is keyed: a positional array is not one.
    assert!(matches!(respond("screen_stream_host_read", br#"["{}"]"#), Err(JsonError::Invalid(_))));
}

#[test]
fn stream_wire_decoders_take_only_objects() {
    // F1: serde's derived decoders take a positional array; Swift's keyed decoder does not.
    let input = call("screen_stream_input_read", json!({"text": r#"["bye"]"#}));
    assert_eq!(input["input"], Value::Null);
    let bye = call("screen_stream_input_read", json!({"text": r#"{"t":"bye"}"#}));
    assert_eq!(bye["endsSession"], true);
    assert_eq!(
        call("screen_stream_host_read", json!({"text": r#"["source","locked"]"#}))["message"],
        Value::Null
    );
    // Nested records too: a display or a pointer given as an array.
    for text in [
        r#"{"t":"displays","displays":[[3456,2234]]}"#,
        r#"{"t":"displays","displays":[{"w":3456,"h":2234}, [1, 2]]}"#,
        r#"{"t":"ptr","person":[0.5,0.5]}"#,
    ] {
        assert_eq!(
            call("screen_stream_host_read", json!({"text": text}))["message"],
            Value::Null,
            "{text}"
        );
    }
    let displays = call(
        "screen_stream_host_read",
        json!({"text": r#"{"t":"displays","displays":[{"w":3456,"h":2234}]}"#}),
    );
    assert_eq!(displays["isDisplays"], true);
}

#[test]
fn stream_cursor_shapes_are_whole() {
    // F2: the host's `cursor` is a `CursorShape`: one missing `png` is no message.
    let shape = json!({"id": "a", "png": "AA==", "w": 0.1, "h": 0.1, "hx": 0.5, "hy": 0.5, "pw": 16, "ph": 16});
    let text = json!({"t": "cursor", "cursor": shape}).to_string();
    let read = call("screen_stream_host_read", json!({"text": text}));
    assert_eq!(read["message"]["cursor"]["png"], "AA==");
    let mut missing = shape;
    missing.as_object_mut().unwrap().remove("png");
    let text = json!({"t": "cursor", "cursor": missing}).to_string();
    assert_eq!(call("screen_stream_host_read", json!({"text": text}))["message"], Value::Null);
}

#[test]
fn stream_capabilities_trim_only_ascii_space_and_tab() {
    // F3: as `screen_cursor_caps` trims, a no-break space stays part of the name.
    let caps = |s: &str| {
        let text = json!({"t": "caps", "s": s}).to_string();
        call("screen_stream_input_read", json!({"text": text}))
    };
    assert_eq!(caps(" telepointers ,\tcursor-shape")["drawsCursorShapes"], true);
    assert_eq!(caps("\u{a0}telepointers")["drawsPointers"], false);
    let host = |s: &str| {
        let text = json!({"t": "caps", "s": s}).to_string();
        call("screen_stream_host_read", json!({"text": text}))["capabilities"].clone()
    };
    assert_eq!(host(" a, ,b\t"), json!(["a", "b"]));
    assert_eq!(host("\u{a0}a"), json!(["\u{a0}a"]));
}

#[test]
fn stream_paste_image_answers_carry_the_id() {
    // F4: the host's `paste-image` answer, encoded once in Rust with the image's id.
    assert_eq!(
        call("screen_stream_paste_image", json!({"outcome": "incomplete", "id": "i"})),
        json!({"text": r#"{"t":"paste-image","s":"incomplete","id":"i"}"#})
    );
    assert_eq!(
        call("screen_stream_paste_image", json!({"outcome": "pasted"})),
        json!({"text": r#"{"t":"paste-image","s":"pasted"}"#})
    );
    assert!(matches!(
        respond("screen_stream_paste_image", br#"{"outcome": "lost"}"#),
        Err(JsonError::Invalid(_))
    ));
    let read = call(
        "screen_stream_host_read",
        json!({"text": r#"{"t":"paste-image","s":"refused","id":"i"}"#}),
    );
    assert_eq!(read["pasteImageOutcome"], "refused");
    assert_eq!(read["message"]["id"], "i");
}
