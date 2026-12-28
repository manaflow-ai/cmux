//! The rd handshake of `--serve`: which service and caps the host grants a
//! viewer's hello, plus single-buffer JSON control framing. Pure, so both are
//! tested on every platform.

use cmux_rd_core::service::{Negotiated, ServiceRefusal, caps, negotiate};
use cmux_rd_proto::{MAX_STREAM_FRAME, SERVICE_REMOTE_BROWSER, STREAM_CONTROL, STREAM_PREFIX_LEN};
use serde::Serialize;

/// The rd caps the host supports: rb input arrives as service input events
/// (rd change C2), and the Mac client sends input only when the welcome
/// grants this cap.
pub const HOST_CAPS: &[&str] = &[caps::INPUT_SERVICE];

/// The welcome's service and caps for a hello of `service` that offers `offered`.
pub fn negotiate_hello(service: &str, offered: &[String]) -> Result<Negotiated, ServiceRefusal> {
    negotiate(service, offered, &[SERVICE_REMOTE_BROWSER], HOST_CAPS)
}

#[derive(Serialize)]
struct BorrowedServiceControl<'a, T: Serialize> {
    t: &'static str,
    service: &'a str,
    body: &'a T,
}

/// Serializes `control` directly into a framed `STREAM_CONTROL` packet
/// (`[kind, len_le_u32, json_bytes]`) in one buffer allocation, matching
/// `serde_json::to_vec` + `cmux_rd_proto::encode_stream_frame`.
pub fn encode_control_frame<T: Serialize>(control: &T) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(256);
    out.extend_from_slice(&[STREAM_CONTROL, 0, 0, 0, 0]);
    serde_json::to_writer(&mut out, control).ok()?;
    let payload_len = out.len().checked_sub(STREAM_PREFIX_LEN)?;
    if payload_len > MAX_STREAM_FRAME {
        return None;
    }
    let len_le = u32::try_from(payload_len).ok()?.to_le_bytes();
    out.get_mut(1..STREAM_PREFIX_LEN)?.copy_from_slice(&len_le);
    Some(out)
}

/// Serializes an `RdControl::Service { service, body }` directly into a framed
/// `STREAM_CONTROL` packet without constructing an intermediate `serde_json::Value`.
pub fn encode_service_control_frame<T: Serialize>(service: &str, body: &T) -> Option<Vec<u8>> {
    encode_control_frame(&BorrowedServiceControl { t: "service", service, body })
}

#[cfg(test)]
mod tests {
    use super::*;
    use cmux_rd_proto::control::Control as RdControl;
    use cmux_rd_proto::encode_stream_frame;
    use cmux_remote_browser::proto::Control as RbControl;

    #[test]
    fn encode_service_control_frame_matches_value_round_trip() -> Result<(), serde_json::Error> {
        let rb = RbControl::Page {
            url: "https://example.test/docs".into(),
            title: "Hello World".into(),
            loading: false,
            can_go_back: true,
            can_go_forward: false,
            background: Some("#121212".into()),
        };
        let Some(fast) = encode_service_control_frame(SERVICE_REMOTE_BROWSER, &rb) else {
            return Err(serde::ser::Error::custom("encode_service_control_frame returned None"));
        };
        let body = serde_json::to_value(&rb)?;
        let json = serde_json::to_vec(&RdControl::Service {
            service: SERVICE_REMOTE_BROWSER.into(),
            body,
        })?;
        let mut expected = Vec::new();
        assert!(encode_stream_frame(STREAM_CONTROL, &json, &mut expected).is_ok());
        assert_eq!(fast.first().copied(), Some(STREAM_CONTROL));
        let fast_payload = fast.get(STREAM_PREFIX_LEN..).unwrap_or_default();
        let expected_payload = expected.get(STREAM_PREFIX_LEN..).unwrap_or_default();
        assert_eq!(
            fast.get(1..STREAM_PREFIX_LEN),
            Some((fast_payload.len() as u32).to_le_bytes().as_slice())
        );
        let fast_val: serde_json::Value = serde_json::from_slice(fast_payload)?;
        let expected_val: serde_json::Value = serde_json::from_slice(expected_payload)?;
        assert_eq!(fast_val, expected_val);
        Ok(())
    }
}
