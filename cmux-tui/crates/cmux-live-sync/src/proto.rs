//! The wire between leader (the Mac) and follower (the VM): frames on one duplex byte stream,
//! each a 4-byte big-endian header length, the header as JSON, a 4-byte body length and the body
//! (file bytes, concatenated in the order the header lists them). Any stream carries it: the
//! machine link's `sync.live` dial, a socketpair in tests, a child's stdio.

use std::io::{self, Read, Write};

use serde::{Deserialize, Serialize};

use crate::replica::{Hash, Outcome};

/// The newest protocol this build speaks, sent in [`Msg::Hello`]'s `protocol`.
pub const PROTOCOL: u32 = 1;
/// The oldest protocol this build still speaks, sent as `protocol_min`. A peer is served while its
/// range overlaps `PROTOCOL_MIN..=PROTOCOL` (hq RFD 0246 rule 2: a range, never a version equality).
/// It goes up only on purpose, in its own PR, once no build in the window needs the older one.
pub const PROTOCOL_MIN: u32 = 1;
/// Largest header or body one frame may carry; a round splits its writes to stay under it.
pub const MAX_FRAME: usize = 64 * 1024 * 1024;
/// Body bytes per apply frame before a round starts the next one.
pub const BATCH_BYTES: usize = 16 * 1024 * 1024;

/// Which side a [`Incompatible`] asks to update.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Update {
    /// The peer is older than this build speaks.
    Peer,
    /// The peer is newer than this build speaks.
    This,
}

/// `version.incompatible`: the peer's protocol range does not overlap this build's. It is returned
/// before any sync state moves, typed so a caller can `downcast_ref` it and show an update action.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Incompatible {
    pub peer_min: u32,
    pub peer_max: u32,
    pub update: Update,
}

impl std::fmt::Display for Incompatible {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let side = match self.update {
            Update::Peer => "the peer",
            Update::This => "this side",
        };
        write!(
            f,
            "version.incompatible: peer speaks live-sync protocol {}..={}, this build {}..={}; update {side}",
            self.peer_min, self.peer_max, PROTOCOL_MIN, PROTOCOL
        )
    }
}

impl std::error::Error for Incompatible {}

/// The protocol a link with a peer naming `peer_max` (and, from builds with ranges, `peer_min`)
/// runs at: the newest both speak. A floor above the peer's newest is ignored.
pub fn negotiate(peer_max: u32, peer_min: Option<u32>) -> Result<u32, Incompatible> {
    let peer_min = peer_min.filter(|min| *min <= peer_max).unwrap_or(peer_max);
    let refuse = |update| Incompatible { peer_min, peer_max, update };
    if peer_max < PROTOCOL_MIN {
        return Err(refuse(Update::Peer));
    }
    if peer_min > PROTOCOL {
        return Err(refuse(Update::This));
    }
    Ok(peer_max.min(PROTOCOL))
}

/// One file's bytes in a body: where they sit is the running sum of `len`s before it.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Item {
    pub path: String,
    /// The path's state; `None` when it is absent (then `len` is 0).
    pub hash: Option<Hash>,
    pub len: u64,
}

/// One change the leader asks the follower to make.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum WireOp {
    /// Put the bytes (the next `len` of the body) at `path` if it holds `expect`.
    Write { path: String, expect: Option<Hash>, hash: Hash, len: u64 },
    /// Remove `path` if it holds `expect`.
    Delete { path: String, expect: Hash },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Msg {
    /// First frame each way. The follower sends the synced revision it holds a copy of.
    Hello {
        /// The newest protocol the sender speaks.
        protocol: u32,
        synced: Option<String>,
        /// The oldest protocol the sender speaks; absent from builds before ranges, which speak
        /// only `protocol`.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        protocol_min: Option<u32>,
    },
    /// The follower's state for some paths (`full`: every path it has; the rest are absent).
    State {
        full: bool,
        entries: Vec<(String, Option<Hash>)>,
        alerts: Vec<String>,
    },
    /// The leader wants these paths' bytes as they are now.
    Fetch {
        id: u64,
        paths: Vec<String>,
    },
    /// The answer to a fetch: an item per path, bytes in the body.
    Blobs {
        id: u64,
        items: Vec<Item>,
    },
    /// Changes for the follower, bytes in the body.
    Apply {
        id: u64,
        ops: Vec<WireOp>,
    },
    /// One outcome per op, in order.
    Applied {
        id: u64,
        outcomes: Vec<Outcome>,
    },
    /// The new synced revision: its id and the paths that moved (`None`: removed). The follower
    /// keeps a copy so a leader that lost its store starts from it, not from empty.
    Synced {
        id: String,
        changes: Vec<(String, Option<Hash>)>,
    },
    /// The whole synced tree (the follower's copy, sent once after Hello when the leader has none).
    SyncedTree {
        id: String,
        tree: Vec<(String, Hash)>,
    },
    Ping,
    Pong,
}

pub fn write_frame(w: &mut impl Write, msg: &Msg, body: &[u8]) -> io::Result<()> {
    let header = serde_json::to_vec(msg).map_err(io::Error::other)?;
    if header.len() > MAX_FRAME || body.len() > MAX_FRAME {
        return Err(io::Error::other("frame too large"));
    }
    let mut envelope = Vec::with_capacity(8 + header.len());
    envelope.extend_from_slice(&u32::try_from(header.len()).unwrap_or(u32::MAX).to_be_bytes());
    envelope.extend_from_slice(&header);
    envelope.extend_from_slice(&u32::try_from(body.len()).unwrap_or(u32::MAX).to_be_bytes());
    w.write_all(&envelope)?;
    if !body.is_empty() {
        w.write_all(body)?;
    }
    w.flush()
}

pub fn read_frame(r: &mut impl Read) -> io::Result<(Msg, Vec<u8>)> {
    let header = read_part(r)?;
    let msg: Msg = serde_json::from_slice(&header).map_err(io::Error::other)?;
    let body = read_part(r)?;
    Ok((msg, body))
}

fn read_part(r: &mut impl Read) -> io::Result<Vec<u8>> {
    let mut len = [0u8; 4];
    r.read_exact(&mut len)?;
    let len = u32::from_be_bytes(len) as usize;
    if len > MAX_FRAME {
        return Err(io::Error::other("frame too large"));
    }
    if len == 0 {
        return Ok(Vec::new());
    }
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf)?;
    Ok(buf)
}

/// Splits a body by its items' lengths.
pub fn split_body(body: &[u8], lens: impl IntoIterator<Item = u64>) -> io::Result<Vec<&[u8]>> {
    let mut at = 0usize;
    let mut out = vec![];
    for len in lens {
        let len = usize::try_from(len).map_err(io::Error::other)?;
        let part =
            body.get(at..at + len).ok_or_else(|| io::Error::other("body shorter than items"))?;
        out.push(part);
        at += len;
    }
    Ok(out)
}

#[cfg(test)]
mod version_tests {
    use super::*;

    /// A build from before ranges sends `{"Hello":{"protocol":1,"synced":null}}`: it decodes, and
    /// this build serves it.
    #[test]
    fn an_old_peer_without_a_range_is_served() {
        let old: Msg = serde_json::from_str(r#"{"Hello":{"protocol":1,"synced":null}}"#).unwrap();
        let Msg::Hello { protocol, protocol_min, .. } = old else { panic!("not a hello") };
        assert_eq!(protocol_min, None);
        assert_eq!(negotiate(protocol, protocol_min), Ok(1));
    }

    /// The previous protocol stays in the window: a peer at `PROTOCOL_MIN` is served.
    #[test]
    fn the_window_keeps_the_oldest_protocol() {
        assert_eq!(negotiate(PROTOCOL_MIN, None), Ok(PROTOCOL_MIN));
    }

    #[test]
    fn a_peer_below_the_window_is_told_to_update() {
        let err = negotiate(PROTOCOL_MIN - 1, None).unwrap_err();
        assert_eq!(err.update, Update::Peer);
        assert!(err.to_string().starts_with("version.incompatible"), "{err}");
    }

    /// A newer peer that still speaks ours is served at ours; one that dropped ours is refused
    /// naming this side.
    #[test]
    fn a_newer_peer_is_served_while_its_range_overlaps() {
        assert_eq!(negotiate(PROTOCOL + 1, Some(PROTOCOL)), Ok(PROTOCOL));
        let err = negotiate(PROTOCOL + 2, Some(PROTOCOL + 1)).unwrap_err();
        assert_eq!(err.update, Update::This);
    }

    /// Old builds ignore the new field; this build's Hello carries it.
    #[test]
    fn hello_carries_the_floor() {
        let hello =
            Msg::Hello { protocol: PROTOCOL, synced: None, protocol_min: Some(PROTOCOL_MIN) };
        let json = serde_json::to_string(&hello).unwrap();
        assert!(json.contains("\"protocol_min\":1"), "{json}");
    }
}
