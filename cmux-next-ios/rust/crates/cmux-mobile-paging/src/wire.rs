//! The window protocol's ids on the wire, as the daemon reads and writes them
//! (`cmux-tui/crates/cmux-tui-core/src/server/list_window.rs`): the FNV-1a 64 hashes, digests as
//! 16 hex digits, the held prefix cut into 64-row chunks, and the reply's segments. These must be
//! the daemon's byte for byte; `tests/daemon_parity.rs` compiles the daemon's own module beside
//! these and checks them against each other.

use serde_json::{Value, json};

/// Rows in one chunk of a held prefix: the prefix is cut into runs of this many from the top (the
/// last may be shorter), so the cut depends on the prefix alone.
pub const CHUNK_ROWS: usize = 64;

const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
const FNV_PRIME: u64 = 0x0100_0000_01b3;

/// FNV-1a 64 of `bytes` (a row's digest is this over the row as the daemon built it).
pub fn fnv1a(bytes: &[u8]) -> u64 {
    let mut hash = FNV_OFFSET;
    for byte in bytes {
        hash = (hash ^ u64::from(*byte)).wrapping_mul(FNV_PRIME);
    }
    hash
}

/// FNV-1a 64 of `ids`, each followed by a newline: a chunk's hash.
pub fn ids_hash<'a>(ids: impl IntoIterator<Item = &'a str>) -> u64 {
    let mut hash = FNV_OFFSET;
    for id in ids {
        for byte in id.as_bytes().iter().chain(b"\n") {
            hash = (hash ^ u64::from(*byte)).wrapping_mul(FNV_PRIME);
        }
    }
    hash
}

/// A digest as the wire carries it: 16 lowercase hex digits.
pub fn digest_text(digest: u64) -> String {
    format!("{digest:016x}")
}

/// A digest from the wire; `None` for anything that is not 1 to 16 hex digits (the daemon's rule:
/// the row is then a row the phone does not hold).
pub fn parse_digest(text: &str) -> Option<u64> {
    if text.is_empty() || text.len() > 16 || !text.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return None;
    }
    u64::from_str_radix(text, 16).ok()
}

/// One run of a held prefix: its first and last ids, how many rows, and the hash of its ids.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chunk {
    pub first: String,
    pub last: String,
    pub rows: usize,
    pub hash: u64,
}

impl Chunk {
    /// `[first, last, n, hash]`, the hash as 16 hex digits.
    pub fn wire(&self) -> Value {
        json!([self.first, self.last, self.rows, digest_text(self.hash)])
    }
}

/// `prefix` cut into [`Chunk`]s of [`CHUNK_ROWS`] from the top.
pub fn chunks_of(prefix: &[String]) -> Vec<Chunk> {
    prefix
        .chunks(CHUNK_ROWS)
        .map(|run| Chunk {
            first: run[0].clone(),
            last: run[run.len() - 1].clone(),
            rows: run.len(),
            hash: ids_hash(run.iter().map(String::as_str)),
        })
        .collect()
}

/// One part of a reply's prefix: request chunks `from..=to` kept as the phone holds them, or rows
/// by id.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Segment {
    Chunks { from: usize, to: usize },
    Ids(Vec<String>),
}

/// What is wrong with a reply: the phone drops its window and reads it again from the start.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WireError(pub String);

impl std::fmt::Display for WireError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for WireError {}

fn bad(what: impl Into<String>) -> WireError {
    WireError(what.into())
}

/// A reply's `prefix`: `[{"c": [i, j]} | {"ids": [...]}]`.
pub fn parse_segments(value: &Value) -> Result<Vec<Segment>, WireError> {
    let parts = value.as_array().ok_or_else(|| bad("prefix is not a list"))?;
    let mut segments = Vec::with_capacity(parts.len());
    for part in parts {
        if let Some(range) = part.get("c") {
            let pair = range.as_array().filter(|pair| pair.len() == 2);
            let ends = pair.and_then(|pair| Some((pair[0].as_u64()?, pair[1].as_u64()?)));
            let (from, to) = ends.ok_or_else(|| bad("a chunk segment is not [i, j]"))?;
            let from = usize::try_from(from).map_err(|_| bad("a chunk index is too large"))?;
            let to = usize::try_from(to).map_err(|_| bad("a chunk index is too large"))?;
            if from > to {
                return Err(bad("a chunk segment runs backwards"));
            }
            segments.push(Segment::Chunks { from, to });
        } else if let Some(ids) = part.get("ids") {
            let ids = ids.as_array().ok_or_else(|| bad("an id segment is not a list"))?;
            let ids = ids
                .iter()
                .map(|id| id.as_str().map(str::to_owned).ok_or_else(|| bad("an id is not text")))
                .collect::<Result<Vec<_>, _>>()?;
            segments.push(Segment::Ids(ids));
        } else {
            return Err(bad("a segment is neither chunks nor ids"));
        }
    }
    Ok(segments)
}

/// The prefix after `segments`, from `held`, the prefix the request's chunks were cut from.
pub fn expand(held: &[String], segments: &[Segment]) -> Result<Vec<String>, WireError> {
    let chunks = held.len().div_ceil(CHUNK_ROWS);
    let mut prefix = Vec::new();
    for segment in segments {
        match segment {
            Segment::Chunks { from, to } => {
                if *to >= chunks {
                    return Err(bad(format!("chunk {to} of {chunks}")));
                }
                let end = ((to + 1) * CHUNK_ROWS).min(held.len());
                prefix.extend_from_slice(&held[from * CHUNK_ROWS..end]);
            }
            Segment::Ids(ids) => prefix.extend(ids.iter().cloned()),
        }
    }
    Ok(prefix)
}

#[cfg(test)]
#[path = "wire_tests.rs"]
mod tests;
