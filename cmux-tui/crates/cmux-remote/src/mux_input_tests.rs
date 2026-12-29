use super::*;
use serde_json::{Value, json};

#[test]
fn one_way_send_round_trips_without_base64_on_the_wire() {
    let packet =
        encode_local_line(br#"{"id":17,"cmd":"send","surface":23,"bytes":"AP+A","no_reply":true}"#)
            .unwrap()
            .unwrap();
    assert_eq!(packet.len(), HEADER_BYTES + 3);
    assert!(!packet.windows(4).any(|window| window == b"AP+A"));

    let input = decode_packet(&packet).unwrap().unwrap();
    assert_eq!(input.request, 17);
    assert_eq!(input.surface, 23);
    assert_eq!(input.bytes, b"\0\xff\x80".as_slice());
    assert_eq!(
        serde_json::from_slice::<Value>(&input.into_local_line().unwrap()).unwrap(),
        json!({"id": 17, "cmd": "send", "surface": 23, "bytes": "AP+A"})
    );
}

#[test]
fn wave160_ab_bench_temp() {
    use std::hint::black_box;
    use std::time::Instant;

    fn old_into_local_line(input: &MuxInput) -> Result<Vec<u8>, serde_json::Error> {
        let mut line = serde_json::to_vec(&json!({
            "id": input.request,
            "cmd": "send",
            "surface": input.surface,
            "bytes": STANDARD.encode(&input.bytes),
        }))?;
        line.push(bn);
        Ok(line)
    }

    fn old_encode_local_line(line: &[u8]) -> Result<Option<Bytes>, MuxInputError> {
        let Ok(value) = serde_json::from_slice::<Value>(line) else {
            return Ok(None);
        };
        let Some(object) = value.as_object() else {
            return Ok(None);
        };
        if object.get("cmd").and_then(Value::as_str) != Some("send") {
            return Ok(None);
        }
        if object.get("no_reply").and_then(Value::as_bool) != Some(true) {
            return Ok(None);
        }
        if object.get("paste").and_then(Value::as_bool).unwrap_or(false)
            || object.get("text").is_some()
        {
            return Ok(None);
        }
        let Some(request) = object.get("id").and_then(Value::as_u64) else {
            return Ok(None);
        };
        let Some(surface) = object.get("surface").and_then(Value::as_u64) else {
            return Ok(None);
        };
        let Some(encoded) = object.get("bytes").and_then(Value::as_str) else {
            return Ok(None);
        };
        let decoded = STANDARD.decode(encoded).map_err(|_| MuxInputError::InvalidBase64)?;
        if decoded.len() > MAX_INPUT_BYTES {
            return Err(MuxInputError::PayloadTooLarge(decoded.len()));
        }
        let mut out = BytesMut::with_capacity(HEADER_BYTES + decoded.len());
        out.put_u8(VERSION_ONE);
        out.put_u8(KIND_SEND);
        out.put_u16_le(0);
        out.put_u64_le(request);
        out.put_u64_le(surface);
        out.extend_from_slice(&decoded);
        Ok(Some(out.freeze()))
    }

    fn old_reply_matching(line: &Bytes, id: &Value) -> Option<Value> {
        let value = serde_json::from_slice::<Value>(line).ok()?;
        (value.get("id") == Some(id)).then_some(value)
    }

    fn old_decode_opened_features(payload: &[u8]) -> (bool, bool) {
        let raw = serde_json::from_slice::<Value>(payload).ok();
        let features =
            raw.as_ref().and_then(|value| value.get("features")).and_then(Value::as_array);
        let has = |name: &str| {
            features
                .map(|items| items.iter().any(|item| item.as_str() == Some(name)))
                .unwrap_or(false)
        };
        (
            has(cmux_remote_protocol::MUX_INPUT_V1_FEATURE),
            has(cmux_remote_protocol::MUX_LINE_ZLIB_V1_FEATURE),
        )
    }

    fn run_ab<F1, F2>(name: &str, iters: u32, mut old_f: F1, mut new_f: F2)
    where
        F1: FnMut(),
        F2: FnMut(),
    {
        for _ in 0..32 {
            old_f();
            new_f();
        }
        let mut old_ns = Vec::with_capacity(7);
        let mut new_ns = Vec::with_capacity(7);
        for t in 0..7 {
            if t % 2 == 0 {
                let s = Instant::now();
                for _ in 0..iters {
                    old_f();
                }
                old_ns.push(s.elapsed().as_nanos() as f64 / f64::from(iters));
                let s = Instant::now();
                for _ in 0..iters {
                    new_f();
                }
                new_ns.push(s.elapsed().as_nanos() as f64 / f64::from(iters));
            } else {
                let s = Instant::now();
                for _ in 0..iters {
                    new_f();
                }
                new_ns.push(s.elapsed().as_nanos() as f64 / f64::from(iters));
                let s = Instant::now();
                for _ in 0..iters {
                    old_f();
                }
                old_ns.push(s.elapsed().as_nanos() as f64 / f64::from(iters));
            }
        }
        old_ns.sort_by(|a, b| a.total_cmp(b));
        new_ns.sort_by(|a, b| a.total_cmp(b));
        let om = old_ns[3];
        let nm = new_ns[3];
        eprintln!("BENCH {name}: old={om:.1} ns/op  new={nm:.1} ns/op  speedup={:.2}x", om / nm);
    }

    // 1. MuxInput::into_local_line (64B + 4KiB)
    let input_64 = MuxInput { request: 987654, surface: 42, bytes: Bytes::from(vec![0x5au8; 64]) };
    let input_4k =
        MuxInput { request: 987654, surface: 42, bytes: Bytes::from(vec![0x5au8; 4096]) };
    assert_eq!(
        serde_json::from_slice::<Value>(&old_into_local_line(&input_64).unwrap()).unwrap(),
        serde_json::from_slice::<Value>(&input_64.clone().into_local_line().unwrap()).unwrap(),
    );
    assert_eq!(
        serde_json::from_slice::<Value>(&old_into_local_line(&input_4k).unwrap()).unwrap(),
        serde_json::from_slice::<Value>(&input_4k.clone().into_local_line().unwrap()).unwrap(),
    );
    run_ab(
        "into_local_line(64B)",
        10_000,
        || {
            black_box(old_into_local_line(black_box(&input_64)).unwrap());
        },
        || {
            black_box(black_box(&input_64).clone().into_local_line().unwrap());
        },
    );
    run_ab(
        "into_local_line(4KiB)",
        2_000,
        || {
            black_box(old_into_local_line(black_box(&input_4k)).unwrap());
        },
        || {
            black_box(black_box(&input_4k).clone().into_local_line().unwrap());
        },
    );

    // 2. encode_local_line (send 1KiB + non-send 16KiB output event)
    let send_1k_line = format!(
        r#"{{"id":17,"cmd":"send","surface":23,"bytes":"{}","no_reply":true}}"#,
        STANDARD.encode(vec![0xabu8; 1024])
    );
    let nonsend_16k_line = format!(
        r#"{{"event":"output","surface":23,"generation":5,"offset":1024,"bytes":"{}"}}"#,
        STANDARD.encode(vec![0x41u8; 16384])
    );
    assert_eq!(
        old_encode_local_line(send_1k_line.as_bytes()).unwrap(),
        encode_local_line(send_1k_line.as_bytes()).unwrap(),
    );
    assert_eq!(
        old_encode_local_line(nonsend_16k_line.as_bytes()).unwrap(),
        encode_local_line(nonsend_16k_line.as_bytes()).unwrap(),
    );
    run_ab(
        "encode_local_line(send 1KiB)",
        5_000,
        || {
            black_box(old_encode_local_line(black_box(send_1k_line.as_bytes())).unwrap());
        },
        || {
            black_box(encode_local_line(black_box(send_1k_line.as_bytes())).unwrap());
        },
    );
    run_ab(
        "encode_local_line(non-send 16KiB)",
        2_000,
        || {
            black_box(old_encode_local_line(black_box(nonsend_16k_line.as_bytes())).unwrap());
        },
        || {
            black_box(encode_local_line(black_box(nonsend_16k_line.as_bytes())).unwrap());
        },
    );

    // 3. mux_client::reply_matching (unsolicited 16KiB event)
    let event_bytes = Bytes::from(nonsend_16k_line.into_bytes());
    let target_id = Value::from(42u64);
    #[derive(serde::Deserialize)]
    struct IdProbe {
        id: Option<Value>,
    }
    let new_reply_matching = |line: &Bytes, id: &Value| -> Option<Value> {
        let probe = serde_json::from_slice::<IdProbe>(line).ok()?;
        if probe.id.as_ref() != Some(id) {
            return None;
        }
        serde_json::from_slice::<Value>(line).ok()
    };
    assert_eq!(
        old_reply_matching(&event_bytes, &target_id),
        new_reply_matching(&event_bytes, &target_id)
    );
    run_ab(
        "reply_matching(unsolicited 16KiB)",
        2_000,
        || {
            black_box(old_reply_matching(black_box(&event_bytes), black_box(&target_id)));
        },
        || {
            black_box(new_reply_matching(black_box(&event_bytes), black_box(&target_id)));
        },
    );

    // 4. mux_resume_order::admit (dropped replay 16KiB output)
    let replay_line = Bytes::from(format!(
        r#"{{"event":"output","surface":7,"generation":3,"offset":100,"bytes":"{}"}}"#,
        STANDARD.encode(vec![bx; 16384])
    ));
    let snapshot_ready =
        Bytes::from(r#"{"event":"snapshot_ready","surface":7,"generation":3,"offset":50000}"#);
    let mut order_new = crate::mux_resume_order::SnapshotResumeOrder::default();
    assert_eq!(order_new.admit(&snapshot_ready).len(), 1);
    assert!(order_new.admit(&replay_line).is_empty());
    // Old path always ran serde_json::from_slice::<Value> + base64 decode on end <= ready_offset
    let old_dropped_trim = |line: &[u8]| -> Option<Bytes> {
        let value = serde_json::from_slice::<Value>(line).ok()?;
        let encoded = value.get("bytes")?.as_str()?;
        let bytes = STANDARD.decode(encoded).ok()?;
        if bytes.len() <= (50000 - 100) {
            return None;
        }
        Some(Bytes::new())
    };
    assert_eq!(old_dropped_trim(&replay_line), None);
    run_ab(
        "resume_order::admit(dropped 16KiB replay)",
        1_000,
        || {
            black_box(old_dropped_trim(black_box(&replay_line)));
        },
        || {
            black_box(order_new.admit(black_box(&replay_line)));
        },
    );

    // 5. bridge::decode_opened features
    let opened_payload =
        br#"{"type":"opened","service":"mux","features":["mux-input-v1","mux-line-zlib-v1"]}"#;
    let old_f = old_decode_opened_features(opened_payload);
    assert_eq!(old_f, (true, true));
    // Test via crate::provider::ProviderError::is_connection_refused & TailnetCarrierMode::parse
    let err = crate::provider::ProviderError::Link(crate::provider::LinkError::Transport(
        "dial tcp 127.0.0.1:443: connect: Connection Refused by peer".to_owned(),
    ));
    assert!(err.is_connection_refused());
    run_ab(
        "ProviderError::is_connection_refused",
        50_000,
        || {
            let m = "dial tcp 127.0.0.1:443: connect: Connection Refused by peer";
            black_box(m.to_ascii_lowercase().contains("connection refused"));
        },
        || {
            black_box(black_box(&err).is_connection_refused());
        },
    );
    run_ab(
        "TailnetCarrierMode::parse",
        100_000,
        || {
            let raw = black_box("  Direct-Only ");
            let r = match raw.trim().to_ascii_lowercase().as_str() {
                "direct-only" | "direct_only" => 2u8,
                "on" => 1u8,
                _ => 0u8,
            };
            black_box(r);
        },
        || {
            black_box(crate::provider::TailnetCarrierMode::parse(black_box("  Direct-Only ")));
        },
    );
}
