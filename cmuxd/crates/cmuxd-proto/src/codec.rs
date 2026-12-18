use serde::Serialize;
use serde::de::DeserializeOwned;
use std::fmt;

/// Maximum wire frame size (8 MiB) protecting daemon & client memory.
pub const MAX_FRAME_BYTES: usize = 8 * 1024 * 1024;

/// Magic header for `cmuxd` v2 binary frames (`C`, `M`, `X`, `2`).
pub const BINARY_MAGIC: [u8; 4] = *b"CMX2";

/// Binary frame header size: 4-byte magic + 1-byte kind + 4-byte payload len + 4-byte checksum.
pub const BINARY_HEADER_BYTES: usize = 13;

/// Frame encoding/decoding error.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CodecError {
    FrameTooLarge { len: usize, max: usize },
    InvalidMagic([u8; 4]),
    Truncated { expected: usize, actual: usize },
    ChecksumMismatch { expected: u32, actual: u32 },
    Json(String),
}

impl fmt::Display for CodecError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::FrameTooLarge { len, max } => write!(f, "frame length {len} exceeds max {max}"),
            Self::InvalidMagic(m) => write!(f, "invalid binary frame magic: {m:?}"),
            Self::Truncated { expected, actual } => {
                write!(
                    f,
                    "truncated frame: expected {expected} bytes, got {actual}"
                )
            }
            Self::ChecksumMismatch { expected, actual } => {
                write!(
                    f,
                    "frame checksum mismatch: expected {expected:#010x}, got {actual:#010x}"
                )
            }
            Self::Json(msg) => write!(f, "json codec error: {msg}"),
        }
    }
}

impl std::error::Error for CodecError {}

/// Encode any serializable frame as a single newline-terminated NDJSON line.
pub fn encode_json_line<T: Serialize>(value: &T) -> Result<Vec<u8>, CodecError> {
    let mut buf = serde_json::to_vec(value).map_err(|e| CodecError::Json(e.to_string()))?;
    if buf.len() > MAX_FRAME_BYTES {
        return Err(CodecError::FrameTooLarge {
            len: buf.len(),
            max: MAX_FRAME_BYTES,
        });
    }
    buf.push(b'\n');
    Ok(buf)
}

/// Decode a single NDJSON line (trailing `\r\n` or `\n` allowed).
pub fn decode_json_line<T: DeserializeOwned>(line: &[u8]) -> Result<T, CodecError> {
    if line.len() > MAX_FRAME_BYTES {
        return Err(CodecError::FrameTooLarge {
            len: line.len(),
            max: MAX_FRAME_BYTES,
        });
    }
    let trimmed = trim_newline(line);
    serde_json::from_slice(trimmed).map_err(|e| CodecError::Json(e.to_string()))
}

fn trim_newline(mut bytes: &[u8]) -> &[u8] {
    while let Some(&last) = bytes.last() {
        if last == b'\n' || last == b'\r' {
            bytes = &bytes[..bytes.len() - 1];
        } else {
            break;
        }
    }
    bytes
}

/// Binary payload kind tag.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum BinaryKind {
    Json = 1,
    RawBytes = 2,
}

impl BinaryKind {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::Json),
            2 => Some(Self::RawBytes),
            _ => None,
        }
    }
}

/// Compute a fast deterministic FNV-1a 32-bit integrity tag for frame payloads.
pub fn fnv1a_32(data: &[u8]) -> u32 {
    let mut hash: u32 = 0x811c_9dc5;
    for &b in data {
        hash ^= u32::from(b);
        hash = hash.wrapping_mul(0x0100_0193);
    }
    hash
}

/// Encode raw payload bytes with a deterministic `CMX2` binary frame header.
pub fn encode_binary_payload(kind: BinaryKind, payload: &[u8]) -> Result<Vec<u8>, CodecError> {
    if payload.len() > MAX_FRAME_BYTES {
        return Err(CodecError::FrameTooLarge {
            len: payload.len(),
            max: MAX_FRAME_BYTES,
        });
    }
    let mut out = Vec::with_capacity(BINARY_HEADER_BYTES + payload.len());
    out.extend_from_slice(&BINARY_MAGIC);
    out.push(kind as u8);
    out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    out.extend_from_slice(&fnv1a_32(payload).to_be_bytes());
    out.extend_from_slice(payload);
    Ok(out)
}

/// Encode a JSON-serializable message into a binary `CMX2` frame.
pub fn encode_binary_json<T: Serialize>(value: &T) -> Result<Vec<u8>, CodecError> {
    let payload = serde_json::to_vec(value).map_err(|e| CodecError::Json(e.to_string()))?;
    encode_binary_payload(BinaryKind::Json, &payload)
}

/// Parse a `CMX2` binary frame header `(kind, payload_len, checksum)`.
pub fn parse_binary_header(header: &[u8]) -> Result<(BinaryKind, usize, u32), CodecError> {
    if header.len() < BINARY_HEADER_BYTES {
        return Err(CodecError::Truncated {
            expected: BINARY_HEADER_BYTES,
            actual: header.len(),
        });
    }
    let magic: [u8; 4] = [header[0], header[1], header[2], header[3]];
    if magic != BINARY_MAGIC {
        return Err(CodecError::InvalidMagic(magic));
    }
    let kind = BinaryKind::from_u8(header[4]).ok_or(CodecError::InvalidMagic(magic))?;
    let len = u32::from_be_bytes([header[5], header[6], header[7], header[8]]) as usize;
    if len > MAX_FRAME_BYTES {
        return Err(CodecError::FrameTooLarge {
            len,
            max: MAX_FRAME_BYTES,
        });
    }
    let checksum = u32::from_be_bytes([header[9], header[10], header[11], header[12]]);
    Ok((kind, len, checksum))
}

/// Decode a complete `CMX2` binary frame from `bytes`, verifying header and checksum.
pub fn decode_binary_payload(bytes: &[u8]) -> Result<(BinaryKind, &[u8]), CodecError> {
    let (kind, len, expected_crc) = parse_binary_header(bytes)?;
    let total = BINARY_HEADER_BYTES + len;
    if bytes.len() < total {
        return Err(CodecError::Truncated {
            expected: total,
            actual: bytes.len(),
        });
    }
    let payload = &bytes[BINARY_HEADER_BYTES..total];
    let actual_crc = fnv1a_32(payload);
    if actual_crc != expected_crc {
        return Err(CodecError::ChecksumMismatch {
            expected: expected_crc,
            actual: actual_crc,
        });
    }
    Ok((kind, payload))
}

/// Decode a JSON message from a complete `CMX2` binary frame.
pub fn decode_binary_json<T: DeserializeOwned>(bytes: &[u8]) -> Result<T, CodecError> {
    let (_, payload) = decode_binary_payload(bytes)?;
    serde_json::from_slice(payload).map_err(|e| CodecError::Json(e.to_string()))
}

/// Deterministic 64-bit FNV-1a hash shared across `cmuxd` crates for stable IDs and socket digests.
pub fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= u64::from(b);
        h = h.wrapping_mul(0x0100_0000_01b3);
    }
    h
}
