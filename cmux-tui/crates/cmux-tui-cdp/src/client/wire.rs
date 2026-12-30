//! Zero-DOM CDP JSON request encoding and screencast base64/PNG frame inspection.

use base64::Engine;

#[inline]
pub(super) fn write_json_str(out: &mut Vec<u8>, value: &str) -> anyhow::Result<()> {
    let bytes = value.as_bytes();
    if bytes.iter().all(|&b| (0x20..=0x7e).contains(&b) && b != b'"' && b != b'\\') {
        out.push(b'"');
        out.extend_from_slice(bytes);
        out.push(b'"');
    } else {
        serde_json::to_writer(out, value)?;
    }
    Ok(())
}

#[inline]
pub(super) fn write_json_f64(out: &mut Vec<u8>, value: f64) -> anyhow::Result<()> {
    if value.is_finite() {
        serde_json::to_writer(out, &value)?;
    } else {
        out.extend_from_slice(b"null");
    }
    Ok(())
}

#[inline]
pub(super) fn push_u64_ascii(out: &mut Vec<u8>, mut value: u64) {
    let mut digits = [0u8; 20];
    let mut pos = digits.len();
    loop {
        pos = pos.saturating_sub(1);
        if let Some(slot) = digits.get_mut(pos) {
            *slot = b'0'.saturating_add(u8::try_from(value.wrapping_rem(10)).unwrap_or(0));
        }
        value = value.wrapping_div(10);
        if value == 0 {
            break;
        }
    }
    if let Some(slice) = digits.get(pos..) {
        out.extend_from_slice(slice);
    }
}

pub(super) fn encode_cdp_request(
    id: u64,
    method: &str,
    session_id: Option<&str>,
    capacity_hint: usize,
    write_params: impl FnOnce(&mut Vec<u8>) -> anyhow::Result<()>,
) -> anyhow::Result<String> {
    let cap = 64usize
        .saturating_add(method.len())
        .saturating_add(session_id.map_or(0, str::len))
        .saturating_add(capacity_hint);
    let mut buf = Vec::with_capacity(cap);
    buf.extend_from_slice(b"{\"id\":");
    push_u64_ascii(&mut buf, id);
    buf.extend_from_slice(b",\"method\":");
    write_json_str(&mut buf, method)?;
    buf.extend_from_slice(b",\"params\":");
    write_params(&mut buf)?;
    if let Some(session_id) = session_id {
        buf.extend_from_slice(b",\"sessionId\":");
        write_json_str(&mut buf, session_id)?;
    }
    buf.push(b'}');
    Ok(String::from_utf8(buf).unwrap_or_default())
}

pub(super) fn png_dimensions(data_b64: &str) -> Option<(u32, u32)> {
    const PNG_HEADER_BYTES: usize = 24;
    const PNG_HEADER_BASE64_BYTES: usize = 32;
    const PNG_SIGNATURE: [u8; 8] = *b"\x89PNG\r\n\x1a\n";

    let encoded_header = data_b64.get(..PNG_HEADER_BASE64_BYTES)?;
    let mut header = [0_u8; PNG_HEADER_BYTES];
    let decoded =
        base64::engine::general_purpose::STANDARD.decode_slice(encoded_header, &mut header).ok()?;
    if decoded != PNG_HEADER_BYTES {
        return None;
    }
    let [
        s0,
        s1,
        s2,
        s3,
        s4,
        s5,
        s6,
        s7,
        l0,
        l1,
        l2,
        l3,
        t0,
        t1,
        t2,
        t3,
        w0,
        w1,
        w2,
        w3,
        h0,
        h1,
        h2,
        h3,
    ] = header;
    if [s0, s1, s2, s3, s4, s5, s6, s7] != PNG_SIGNATURE
        || [l0, l1, l2, l3] != [0, 0, 0, 13]
        || [t0, t1, t2, t3] != *b"IHDR"
    {
        return None;
    }
    let width = u32::from_be_bytes([w0, w1, w2, w3]);
    let height = u32::from_be_bytes([h0, h1, h2, h3]);
    (width > 0 && height > 0).then_some((width, height))
}

const B64_BODY_BAD: [u8; 256] = [
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1,
    1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1,
    1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
    1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,
];

#[inline]
fn b64_body_bad(b: u8) -> u8 {
    // LLVM eliminates the bounds check because `usize::from(b) < 256 == B64_BODY_BAD.len()`.
    B64_BODY_BAD.get(usize::from(b)).copied().unwrap_or(1)
}

/// The decoded length of canonical padded standard base64, or `None`.
/// Validates every 4-byte body quantum via an 8-way unrolled 256-byte LUT
/// (avoiding bit-packing and output buffer writes) and uses `base64::STANDARD`
/// on the final 4-byte quantum for canonical trailing-bit and padding checks.
pub(super) fn canonical_base64_decoded_len(input: &str) -> Option<usize> {
    let bytes = input.as_bytes();
    let len = bytes.len();
    if len == 0 {
        return Some(0);
    }
    if len & 3 != 0 {
        return None;
    }
    let body_len = len.checked_sub(4)?;
    let body = bytes.get(..body_len)?;
    let mut bad = 0u8;
    let mut chunks = body.chunks_exact(8);
    for chunk in &mut chunks {
        if let [b0, b1, b2, b3, b4, b5, b6, b7] = *chunk {
            bad |= b64_body_bad(b0)
                | b64_body_bad(b1)
                | b64_body_bad(b2)
                | b64_body_bad(b3)
                | b64_body_bad(b4)
                | b64_body_bad(b5)
                | b64_body_bad(b6)
                | b64_body_bad(b7);
        }
    }
    for &b in chunks.remainder() {
        bad |= b64_body_bad(b);
    }
    if bad != 0 {
        return None;
    }
    let tail = bytes.get(body_len..)?;
    let mut out = [0_u8; 3];
    let tail_len = base64::engine::general_purpose::STANDARD.decode_slice(tail, &mut out).ok()?;
    (body_len / 4).checked_mul(3)?.checked_add(tail_len)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn push_u64_ascii_and_encode_cdp_request_match_serde_json() {
        for v in [0u64, 1, 9, 10, 42, 99, 100, u64::from(u32::MAX), u64::MAX] {
            let mut out = Vec::new();
            push_u64_ascii(&mut out, v);
            assert_eq!(String::from_utf8(out).unwrap(), v.to_string());
        }
        let encoded = encode_cdp_request(7, "Page.navigate", Some("sess-1"), 32, |buf| {
            buf.extend_from_slice(b"{\"url\":");
            write_json_str(buf, "https://example.com/?a=1&b=\"q\"")?;
            buf.push(b'}');
            Ok(())
        })
        .unwrap();
        let parsed: serde_json::Value = serde_json::from_str(&encoded).unwrap();
        assert_eq!(
            parsed,
            serde_json::json!({
                "id": 7,
                "method": "Page.navigate",
                "params": { "url": "https://example.com/?a=1&b=\"q\"" },
                "sessionId": "sess-1",
            })
        );
    }
}
