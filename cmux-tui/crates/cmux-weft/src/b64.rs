//! Base64 helpers: standard alphabet for keys (as WireGuard prints them),
//! URL-safe without padding for tickets.

use base64::Engine;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};

pub fn encode_key(key: &[u8]) -> String {
    STANDARD.encode(key)
}

/// Encode a 32-byte key into a 44-byte stack buffer without allocating.
#[cfg(feature = "crypto")]
pub(crate) fn encode_key_buf<'a>(key: &[u8; 32], out: &'a mut [u8; 44]) -> &'a str {
    let len = STANDARD.encode_slice(key, out).unwrap_or(0);
    std::str::from_utf8(out.get(..len).unwrap_or(&[])).unwrap_or("")
}

/// A 32-byte key in standard base64, or `None`.
pub fn decode_key(text: &str) -> Option<[u8; 32]> {
    // Standard padded base64 of 32 bytes is always 44 ASCII bytes.
    if text.len() != 44 {
        return None;
    }
    // `decode_slice` requires `out.len() >= (input.len() + 3) / 4 * 3` = 33.
    let mut buf = [0u8; 33];
    let written = STANDARD.decode_slice(text.as_bytes(), &mut buf).ok()?;
    if written != 32 {
        return None;
    }
    let mut key = [0u8; 32];
    key.copy_from_slice(buf.get(..32)?);
    Some(key)
}

pub fn encode_url(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

/// Append URL-safe unpadded base64 directly to `out`.
#[cfg(feature = "crypto")]
pub(crate) fn encode_url_into(bytes: &[u8], out: &mut String) {
    URL_SAFE_NO_PAD.encode_string(bytes, out);
}

pub fn decode_url(text: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(text.as_bytes()).ok()
}

/// Decode URL-safe unpadded base64 into a caller-provided buffer.
#[cfg(any(feature = "crypto", feature = "full"))]
pub(crate) fn decode_url_slice(text: &str, out: &mut [u8]) -> Option<usize> {
    URL_SAFE_NO_PAD.decode_slice(text.as_bytes(), out).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_key_stack_matches_standard_decoder() {
        let key = [0xA5u8; 32];
        let encoded = encode_key(&key);
        assert_eq!(encoded.len(), 44);
        assert_eq!(decode_key(&encoded), Some(key));

        #[cfg(feature = "crypto")]
        {
            let mut buf = [0u8; 44];
            assert_eq!(encode_key_buf(&key, &mut buf), encoded);
        }

        assert_eq!(decode_key(""), None);
        assert_eq!(decode_key(&encode_key(&[0u8; 31])), None);
        assert_eq!(decode_key(&encode_key(&[0u8; 33])), None);
        assert_eq!(decode_key(&"!".repeat(44)), None);
        assert_eq!(decode_key(&"A".repeat(44)), None);
    }
}
