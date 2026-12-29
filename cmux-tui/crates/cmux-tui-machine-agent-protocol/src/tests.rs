use serde_json::json;

use super::*;

fn id(value: &str) -> OpaqueId {
    OpaqueId::new(value).unwrap()
}

fn secret() -> MachineSecret {
    MachineSecret::new("0123456789abcdef0123456789abcdef").unwrap()
}

#[test]
fn hello_and_migration_frames_match_the_v1_wire_shape() {
    let hello = Envelope::new(Message::Hello(Hello {
        machine_id: id("machine-1"),
        secret: secret(),
        connection_nonce: id("connection-1"),
        session: SessionName::new("agents").unwrap(),
        agent_version: AgentVersion::new("0.1.0").unwrap(),
        minimum_generation: 7,
        migration: Some(MigrationProof {
            generation: 8,
            token: MigrationToken::new("migration-token-1234").unwrap(),
        }),
    }));
    assert_eq!(
        serde_json::to_value(&hello).unwrap(),
        json!({
            "protocol": "cmux.machine-agent",
            "version": 1,
            "message": {
                "type": "hello",
                "body": {
                    "machine_id": "machine-1",
                    "secret": "0123456789abcdef0123456789abcdef",
                    "connection_nonce": "connection-1",
                    "session": "agents",
                    "agent_version": "0.1.0",
                    "minimum_generation": 7,
                    "migration": {
                        "generation": 8,
                        "token": "migration-token-1234"
                    }
                }
            }
        })
    );
    let debug = format!("{hello:?}");
    assert!(!debug.contains("0123456789abcdef"));
    assert!(!debug.contains("migration-token"));
}

#[test]
fn data_is_base64_bounded_and_redacted_from_debug() {
    let frame = Envelope::new(Message::Data(StreamData {
        stream_id: 9,
        payload: DataPayload::new(b"\0secret\n".to_vec()).unwrap(),
    }));
    let encoded = serde_json::to_value(&frame).unwrap();
    assert_eq!(encoded["message"]["body"]["payload"], "AHNlY3JldAo");
    assert_eq!(serde_json::from_value::<Envelope>(encoded).unwrap(), frame);
    assert!(!format!("{frame:?}").contains("secret"));
    assert!(DataPayload::new(vec![0; MAX_DATA_BYTES + 1]).is_err());
}

#[test]
fn strict_decode_rejects_downgraded_oversized_and_ambiguous_values() {
    let wrong_version = json!({
        "protocol": "cmux.machine-agent",
        "version": 0,
        "message": {"type": "ping", "body": {"nonce": 1}}
    });
    assert!(serde_json::from_value::<Envelope>(wrong_version).is_err());

    let unknown = json!({
        "protocol": "cmux.machine-agent",
        "version": 1,
        "message": {
            "type": "open",
            "body": {
                "stream_id": 1,
                "open_id": "open-1",
                "initial_window": 1024,
                "command": "sh"
            }
        }
    });
    assert!(serde_json::from_value::<Envelope>(unknown).is_err());

    let unknown_wrapper_field = json!({
        "protocol": "cmux.machine-agent",
        "version": 1,
        "message": {
            "type": "ping",
            "body": {"nonce": 1},
            "extra": "future-semantics"
        }
    });
    assert!(serde_json::from_value::<Envelope>(unknown_wrapper_field).is_err());
    assert!(PairingCode::new(" code").is_err());
    assert!(PairingCode::new("CODE\n123").is_err());
    assert!(OpaqueId::new("x".repeat(MAX_ID_BYTES + 1)).is_err());
    assert!(SessionName::new("../agents").is_err());
    assert!(HeartbeatIntervalMs::new(MIN_HEARTBEAT_INTERVAL_MS - 1).is_err());
    assert!(HeartbeatIntervalMs::new(MAX_HEARTBEAT_INTERVAL_MS + 1).is_err());

    let busy_loop_heartbeat = json!({
        "protocol": "cmux.machine-agent",
        "version": 1,
        "message": {
            "type": "registered",
            "body": {
                "machine_id": "machine-1",
                "generation": 1,
                "heartbeat_interval_ms": 0
            }
        }
    });
    assert!(serde_json::from_value::<Envelope>(busy_loop_heartbeat).is_err());

    let oversized_payload = json!({
        "protocol": "cmux.machine-agent",
        "version": 1,
        "message": {
            "type": "data",
            "body": {
                "stream_id": 1,
                "payload": "A".repeat(MAX_DATA_BYTES.div_ceil(3) * 4 + 1)
            }
        }
    });
    assert!(serde_json::from_value::<Envelope>(oversized_payload).is_err());
}

#[test]
fn credential_wrappers_compare_without_exposing_values() {
    assert_eq!(secret(), secret());
    assert_ne!(secret(), MachineSecret::new("fedcba9876543210fedcba9876543210").unwrap());
    assert_eq!(
        MigrationToken::new("migration-token-1234").unwrap(),
        MigrationToken::new("migration-token-1234").unwrap()
    );
    assert_ne!(PairingCode::new("ABCD-EFGH").unwrap(), PairingCode::new("WXYZ-1234").unwrap());
}

#[test]
fn every_message_round_trips() {
    let messages = vec![
        Message::Registered(Registered {
            machine_id: id("machine-1"),
            generation: 4,
            pairing_code: Some(PairingCode::new("ABCD-EFGH").unwrap()),
            heartbeat_interval_ms: HeartbeatIntervalMs::new(1_000).unwrap(),
        }),
        Message::ReconnectGeneration(ReconnectGeneration {
            generation: 5,
            token: MigrationToken::new("migration-token-1234").unwrap(),
        }),
        Message::GenerationReady(GenerationReady { from_generation: 4, to_generation: 5 }),
        Message::GenerationRejected(GenerationRejected {
            generation: 5,
            code: ErrorCode::new("replay").unwrap(),
        }),
        Message::DrainComplete(DrainComplete { generation: 4 }),
        Message::Open(OpenStream { stream_id: 1, open_id: id("open-1"), initial_window: 4096 }),
        Message::Opened(StreamOpened { stream_id: 1, receive_window: 4096 }),
        Message::Reject(StreamRejected { stream_id: 1, code: ErrorCode::new("replay").unwrap() }),
        Message::Data(StreamData {
            stream_id: 1,
            payload: DataPayload::new(vec![1, 2, 3]).unwrap(),
        }),
        Message::Window(StreamWindow { stream_id: 1, bytes: 3 }),
        Message::Close(StreamClosed { stream_id: 1, code: ErrorCode::new("eof").unwrap() }),
        Message::Ping(Heartbeat { nonce: 1 }),
        Message::Pong(Heartbeat { nonce: 1 }),
    ];
    for message in messages {
        let frame = Envelope::new(message);
        let encoded = serde_json::to_vec(&frame).unwrap();
        assert!(encoded.len() <= MAX_FRAME_BYTES);
        assert_eq!(serde_json::from_slice::<Envelope>(&encoded).unwrap(), frame);
    }
}

mod version_range {
    use crate::{
        Envelope, PROTOCOL_MAX, PROTOCOL_MIN, PROTOCOL_VERSION, VersionIncompatible, VersionPeek,
        speaks,
    };

    #[test]
    fn this_build_reads_its_own_version_and_the_legacy_single_number() {
        assert!(speaks(PROTOCOL_VERSION));
        // Every build before the range wrote `"version": 1`.
        assert!(speaks(1));
        const {
            assert!(PROTOCOL_MIN <= PROTOCOL_MAX);
            assert!(
                PROTOCOL_MAX <= 1 || PROTOCOL_MIN < PROTOCOL_MAX,
                "PROTOCOL_MIN must stay at most MAX - 1"
            );
        }
    }

    #[test]
    fn a_newer_peer_frame_is_a_typed_refusal_naming_this_side() {
        let frame = serde_json::json!({
            "protocol": "cmux.machine-agent",
            "version": PROTOCOL_MAX + 1,
            "message": {"type": "ping", "body": {"nonce": 1, "future": true}},
        });
        assert!(serde_json::from_value::<Envelope>(frame.clone()).is_err());
        let peek: VersionPeek = serde_json::from_value(frame).unwrap();
        let refusal = peek.check().unwrap();
        assert_eq!(refusal, VersionIncompatible { theirs: PROTOCOL_MAX + 1 });
        assert_eq!(refusal.update_side(), "self");
        assert_eq!(refusal.action(), "update cmux");
        assert!(refusal.to_string().starts_with("version.incompatible"));
    }

    #[test]
    fn an_older_peer_below_the_floor_names_the_peer() {
        let refusal = VersionIncompatible { theirs: 0 };
        assert_eq!(refusal.update_side(), "peer");
        assert_eq!(refusal.action(), "update the cmux server");
    }

    #[test]
    fn an_in_range_frame_peeks_clean() {
        let peek: VersionPeek =
            serde_json::from_value(serde_json::json!({"version": PROTOCOL_VERSION})).unwrap();
        assert_eq!(peek.check(), None);
    }
}

#[test]
fn data_payload_round_trips_across_stack_and_tls_boundaries_and_owned_value() {
    for len in [0usize, 1, 2, 3, 64, 384, 385, 3071, 3072, 3073, 4096, MAX_DATA_BYTES] {
        let raw: Vec<u8> = (0..len).map(|i| (i.wrapping_mul(31) & 0xff) as u8).collect();
        let payload = DataPayload::new(raw.clone()).expect("within limit");
        let json = serde_json::to_string(&payload).expect("serialize");
        let decoded_str: DataPayload = serde_json::from_str(&json).expect("deserialize str");
        assert_eq!(decoded_str.as_bytes(), raw.as_slice(), "len={len}");

        // Exercise visit_string via serde_json::Value
        let val: serde_json::Value = serde_json::from_str(&json).expect("value");
        let decoded_val: DataPayload = serde_json::from_value(val).expect("deserialize value");
        assert_eq!(decoded_val.as_bytes(), raw.as_slice(), "val len={len}");
    }

    // Oversized base64 string is rejected before decoding
    let too_big = format!("\"{}\"", "A".repeat(MAX_ENCODED_DATA_BYTES + 4));
    assert!(serde_json::from_str::<DataPayload>(&too_big).is_err());
    // Invalid base64 is rejected
    assert!(serde_json::from_str::<DataPayload>("\"!!!not-base64!!!\"").is_err());
}

#[test]
fn identifier_and_text_validators_match_reference_parity() {
    for b in 0u8..=255 {
        assert_eq!(
            is_identifier_byte(b),
            b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b':'),
            "byte {b:#04x}"
        );
    }

    for sample in [
        "",
        " ",
        "a",
        " a",
        "a ",
        "hello world",
        "hello\tworld",
        "hello\nworld",
        "hello\x7fworld",
        "café",
        "\u{00a0}café",
        "café\u{00a0}",
        "ok\u{0085}ctrl",
    ] {
        let expected = !sample.is_empty()
            && sample.len() <= 64
            && sample.trim() == sample
            && !sample.chars().any(char::is_control);
        assert_eq!(valid_text(sample, 1, 64), expected, "sample={sample:?}");
    }
}

#[test]
fn version_incompatible_display_matches_expected_text() {
    let older = VersionIncompatible { theirs: 0 };
    assert_eq!(
        older.to_string(),
        "version.incompatible: the peer speaks machine-agent protocol 0 and this build 1; update the cmux server"
    );
    let newer = VersionIncompatible { theirs: 99 };
    assert_eq!(
        newer.to_string(),
        "version.incompatible: the peer speaks machine-agent protocol 99 and this build 1; update cmux"
    );
}
