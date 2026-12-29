//! The peer identity stamp: the first line the link writes on a stream it
//! hands to the daemon's remote entry. Only the link writes it, and the
//! daemon reads it only on its remote entry, after the entry verified that
//! the connecting process is the link ([`crate::caller`]). The peer's own
//! bytes follow the stamp; nothing the peer sends can stand in for it.
//!
//! The optional `check` names a control-plane check the link made for this
//! stream ([`StampCheck`]). The link writes it only after the check passed;
//! the daemon records its signed issue time as the install's good check
//! (the 24 h / 72 h offline limits), never the delivery time. A peer cannot set it: the stamp is the first line, the
//! link writes it before any peer byte, and the daemon reads it only there.

use serde::{Deserialize, Serialize};

/// The caller's machine role signed by CloudDO for this individual dial.
#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum VmKind {
    Owner,
    Team,
}

/// The longest stamp line the daemon reads before it gives up.
pub const MAX_STAMP_BYTES: usize = 1024;

/// The longest identifier in a stamp.
pub const MAX_ID_BYTES: usize = 128;

/// The peer the link verified: the install that owns the WireGuard key the
/// stream came from, and the user and team the pairing record names.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LinkPeer {
    pub install: String,
    pub user: String,
    pub team: String,
}

/// A control-plane check the link made for this stream.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StampCheck {
    /// A Cloud host's token verifier accepted a control-plane link token for
    /// this stream (cloud-client-contract.md 1.7). The control plane mints
    /// no token for a revoked install.
    LinkToken {
        /// The verified token's `iat`, converted to Unix milliseconds by the verifier.
        issued_at_ms: u64,
    },
    /// A Native token's signed role. Missing legacy roles never imply ownership.
    NativeLinkToken { issued_at_ms: u64, vm_kind: Option<VmKind> },
}

/// One parsed stamp: the verified peer and the check the link made, if any.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Stamp {
    pub peer: LinkPeer,
    pub check: Option<StampCheck>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct StampLine {
    link_peer: LinkPeer,
    #[serde(default)]
    check: Option<CheckKind>,
    #[serde(default)]
    check_issued_at_ms: Option<u64>,
    #[serde(default, deserialize_with = "present_vm_kind")]
    native_vm_kind: Option<VmKind>,
}

fn present_vm_kind<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<VmKind>, D::Error> {
    VmKind::deserialize(deserializer).map(Some)
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum CheckKind {
    LinkToken,
    NativeLinkToken,
}

/// Why a stamp line was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StampError {
    /// Not a JSON object with exactly `link_peer {install, user, team}`.
    Malformed,
    /// An identifier is empty, too long, or uses a character outside
    /// `A-Z a-z 0-9 _ - . :`.
    InvalidId,
    /// The line is longer than [`MAX_STAMP_BYTES`].
    TooLong,
}

impl std::fmt::Display for StampError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            Self::Malformed => "malformed link peer stamp",
            Self::InvalidId => "invalid identifier in link peer stamp",
            Self::TooLong => "link peer stamp is too long",
        })
    }
}

impl std::error::Error for StampError {}

/// True for a non-empty identifier of at most [`MAX_ID_BYTES`] bytes from
/// `A-Z a-z 0-9 _ - . :`.
pub fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_ID_BYTES
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'_' | b'-' | b'.' | b':'))
}

impl LinkPeer {
    /// Every identifier is valid ([`valid_id`]).
    pub fn is_valid(&self) -> bool {
        valid_id(&self.install) && valid_id(&self.user) && valid_id(&self.team)
    }
}

/// The stamp line for `peer`, without the trailing newline. `check` only
/// after that check passed for this stream.
pub fn encode(peer: &LinkPeer, check: Option<StampCheck>) -> Result<String, StampError> {
    use std::fmt::Write as _;
    if !peer.is_valid() {
        return Err(StampError::InvalidId);
    }
    let (check_str, check_issued_at_ms, native_vm_kind) = match check {
        None => (None, None, None),
        Some(StampCheck::LinkToken { issued_at_ms }) if issued_at_ms > 0 => {
            (Some("link_token"), Some(issued_at_ms), None)
        }
        Some(StampCheck::NativeLinkToken { issued_at_ms, vm_kind }) if issued_at_ms > 0 => {
            (Some("native_link_token"), Some(issued_at_ms), vm_kind)
        }
        Some(_) => return Err(StampError::Malformed),
    };
    // `peer.is_valid()` guarantees `[A-Za-z0-9_.-:]` only, so no JSON escaping is ever needed.
    let cap = 64usize
        .saturating_add(peer.install.len())
        .saturating_add(peer.user.len())
        .saturating_add(peer.team.len())
        .saturating_add(if check_str.is_some() { 96 } else { 0 });
    let mut out = String::with_capacity(cap);
    out.push_str("{\"link_peer\":{\"install\":\"");
    out.push_str(&peer.install);
    out.push_str("\",\"user\":\"");
    out.push_str(&peer.user);
    out.push_str("\",\"team\":\"");
    out.push_str(&peer.team);
    out.push_str("\"}");
    if let Some(kind) = check_str {
        out.push_str(",\"check\":\"");
        out.push_str(kind);
        out.push('"');
    }
    if let Some(ms) = check_issued_at_ms {
        out.push_str(",\"check_issued_at_ms\":");
        let _ = write!(&mut out, "{ms}");
    }
    if let Some(vm) = native_vm_kind {
        out.push_str(",\"native_vm_kind\":\"");
        out.push_str(match vm {
            VmKind::Owner => "owner",
            VmKind::Team => "team",
        });
        out.push('"');
    }
    out.push('}');
    Ok(out)
}

/// Parse one stamp line (a trailing newline is allowed).
pub fn parse(line: &str) -> Result<Stamp, StampError> {
    let line = line.strip_suffix('\n').unwrap_or(line);
    if line.len() > MAX_STAMP_BYTES {
        return Err(StampError::TooLong);
    }
    let StampLine { link_peer, check, check_issued_at_ms, native_vm_kind } =
        serde_json::from_str(line).map_err(|_| StampError::Malformed)?;
    if !link_peer.is_valid() {
        return Err(StampError::InvalidId);
    }
    let check = match (check, check_issued_at_ms, native_vm_kind) {
        (None, None, None) => None,
        (Some(CheckKind::LinkToken), Some(issued_at_ms), None) if issued_at_ms > 0 => {
            Some(StampCheck::LinkToken { issued_at_ms })
        }
        (Some(CheckKind::NativeLinkToken), Some(issued_at_ms), vm_kind) if issued_at_ms > 0 => {
            Some(StampCheck::NativeLinkToken { issued_at_ms, vm_kind })
        }
        _ => return Err(StampError::Malformed),
    };
    Ok(Stamp { peer: link_peer, check })
}

#[cfg(test)]
#[path = "stamp_tests.rs"]
mod tests;
