//! The cmux pane protocol (draft v0): one typed, engine-neutral protocol
//! between surfaces (pages), providers and the control-plane router.
//!
//! - [`envelope`]: the JSON envelope; [`frame`]: length-prefixed framing.
//! - `transport`, `ws` (`full`): one transport interface and its adapters;
//!   `rpc` (`full`): typed calls and subscriptions on top.
//! - `stream` (`full`): credit-based byte-stream flow control.
//! - `token` (`full`): Ed25519 capability tokens.
//! - `op`, `ir`, `catalog` (`full`): op declarations and the emitted IR.
//! - `provider` (`full`): data-plane serving with first-frame auth.
//! - `router` (`full`): the control plane (its sockets are unix only).
//! - `git` (`full`): `cmux.git.status` and `cmux.git.diff`.

// The crash ratchet keeps this crate at zero production panics
// (plans/cmux-next/crash-elimination.md section 6).
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented,
        clippy::exit
    )
)]

#[cfg(feature = "full")]
pub mod catalog;
pub mod envelope;
pub mod error;
#[cfg(feature = "full")]
pub mod example;
pub mod frame;
#[cfg(feature = "full")]
pub mod git;
#[cfg(feature = "full")]
pub mod ir;
#[cfg(feature = "full")]
mod ir_merge;
#[cfg(feature = "full")]
pub mod net;
#[cfg(feature = "full")]
pub mod op;
#[cfg(feature = "full")]
pub mod provider;
#[cfg(feature = "full")]
pub mod router;
#[cfg(feature = "full")]
pub mod rpc;
#[cfg(feature = "full")]
pub mod scope_class;
#[cfg(feature = "full")]
pub mod stream;
#[cfg(feature = "full")]
pub mod token;
#[cfg(feature = "full")]
pub mod transport;
#[cfg(feature = "full")]
pub mod vectors;
#[cfg(feature = "full")]
pub mod ws;

#[cfg(test)]
mod feature_gate_tests {
    use bytes::Bytes;

    #[test]
    fn lean_wire_envelope_and_frame_round_trip() {
        let env = crate::envelope::Envelope::Ok { id: 1, value: serde_json::json!({"ok": true}) };
        let encoded_json = env.encode();
        let decoded_env = crate::envelope::Envelope::decode(&encoded_json).unwrap();
        assert_eq!(decoded_env, env);

        let frame_bytes = crate::frame::encode(&crate::frame::Message::Text(encoded_json)).unwrap();
        let (msg, consumed) = crate::frame::decode(&frame_bytes).unwrap().unwrap();
        assert_eq!(consumed, frame_bytes.len());
        assert!(matches!(msg, crate::frame::Message::Text(_)));

        let data = crate::frame::DataFrame {
            stream: 3,
            credit: 4096,
            payload: Bytes::from_static(b"hello"),
        };
        assert_eq!(crate::frame::DataFrame::decode(&data.encode()), Some(data));
        assert_eq!(crate::error::BAD_MESSAGE, "cmux.protocol.bad_message");

        // Invalid UTF-8 text frame fails cleanly without returning a message.
        let mut bad_frame = Vec::with_capacity(6);
        bad_frame.extend_from_slice(&2u32.to_be_bytes());
        bad_frame.extend_from_slice(&[0xff, 0xfe]);
        assert!(matches!(crate::frame::decode(&bad_frame), Err(crate::frame::FrameError::NotUtf8)));
    }

    #[cfg(feature = "full")]
    #[test]
    fn canonical_digest_and_catalog_lookup_parity() {
        let catalog = crate::catalog::catalog();
        assert_eq!(catalog.digest(), crate::ir::digest_text(&catalog.ir_text()));
        for op in catalog.ops() {
            assert_eq!(catalog.op_decl(&op.name), Some(op));
            assert_eq!(crate::ir::mcp_tool_name(&op.name), op.name.replace(['.', '-'], "_"));
        }
        assert_eq!(catalog.op_decl("nonexistent.op.name"), None);
        for ev in &catalog.ir()["events"].as_array().cloned().unwrap_or_default() {
            if let Some(name) = ev.get("name").and_then(serde_json::Value::as_str) {
                assert!(catalog.event_decl(name).is_some());
            }
        }
        let unsorted = serde_json::json!({"z": 1, "a": {"y": 2, "b": [3, {"d": 4, "c": 5}]}});
        let canon_ref = crate::ir::canonical(&unsorted);
        let canon_own = crate::ir::canonical_owned(unsorted);
        assert_eq!(canon_ref, canon_own);
        let sorted_keys: Vec<&str> =
            canon_own.as_object().unwrap().keys().map(String::as_str).collect();
        assert_eq!(sorted_keys, vec!["a", "z"]);
    }
}
