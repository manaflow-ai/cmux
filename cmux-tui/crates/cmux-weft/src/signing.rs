//! Device request signatures.
//!
//! Every device call to the coordinator is signed by the device's machine
//! key over `weft-v1`, the method, the path with query, the timestamp, a
//! random nonce and the SHA-256 of the body. TLS gives confidentiality; the
//! signature binds the request to the device so a captured request cannot be
//! replayed (nonce cache), delayed (60 s window) or altered.

use std::collections::{HashSet, VecDeque};
use std::hash::{Hash, Hasher};

use sha2::{Digest, Sha256};

use crate::keys::{SigningKey, verify};

/// Allowed clock difference between device and coordinator.
pub const MAX_SKEW_MS: u64 = 60_000;
/// How long a nonce is remembered; longer than the whole accepted window.
const NONCE_TTL_MS: u64 = 2 * MAX_SKEW_MS + 1_000;
/// Remembered nonces at most; beyond this the oldest are forgotten early,
/// which can only refuse more, never accept a replay inside the window,
/// because a request older than the window fails the clock check.
const MAX_NONCES: usize = 200_000;
/// Unpadded URL-safe base64 of a 64-byte Ed25519 signature is always 86 bytes.
const SIG_B64_LEN: usize = 86;

pub const HEADER_NODE: &str = "weft-node";
pub const HEADER_TS: &str = "weft-ts";
pub const HEADER_NONCE: &str = "weft-nonce";
pub const HEADER_SIG: &str = "weft-sig";

/// The four signature headers of one request.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SignedHeaders {
    pub node: String,
    pub ts: String,
    pub nonce: String,
    pub sig: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SignError {
    Malformed,
    Clock,
    BadSignature,
    Replay,
}

impl std::fmt::Display for SignError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(match self {
            Self::Malformed => "malformed signature headers",
            Self::Clock => "request time outside the accepted window",
            Self::BadSignature => "bad signature",
            Self::Replay => "replayed request",
        })
    }
}

fn with_message<R>(
    node: &str,
    method: &str,
    path: &str,
    ts: &str,
    nonce: &str,
    body: &[u8],
    f: impl FnOnce(&[u8]) -> R,
) -> R {
    const PREFIX: &[u8] = b"weft-v1\n";
    let digest = Sha256::digest(body);
    let total = PREFIX
        .len()
        .saturating_add(node.len())
        .saturating_add(1)
        .saturating_add(method.len())
        .saturating_add(1)
        .saturating_add(path.len())
        .saturating_add(1)
        .saturating_add(ts.len())
        .saturating_add(1)
        .saturating_add(nonce.len())
        .saturating_add(1)
        .saturating_add(64);

    if total <= 512 {
        let mut buf = [0u8; 512];
        let mut pos = 0usize;
        let parts: [&[u8]; 11] = [
            PREFIX,
            node.as_bytes(),
            b"\n",
            method.as_bytes(),
            b"\n",
            path.as_bytes(),
            b"\n",
            ts.as_bytes(),
            b"\n",
            nonce.as_bytes(),
            b"\n",
        ];
        for part in parts {
            let end = pos.saturating_add(part.len());
            if let Some(dst) = buf.get_mut(pos..end) {
                dst.copy_from_slice(part);
            }
            pos = end;
        }
        for &byte in digest.as_slice() {
            let end = pos.saturating_add(2);
            if let Some(dst) = buf.get_mut(pos..end) {
                dst.copy_from_slice(&[crate::hex_nibble(byte >> 4), crate::hex_nibble(byte)]);
            }
            pos = end;
        }
        f(buf.get(..pos).unwrap_or(&[]))
    } else {
        let mut out = Vec::with_capacity(total);
        out.extend_from_slice(PREFIX);
        out.extend_from_slice(node.as_bytes());
        out.push(b'\n');
        out.extend_from_slice(method.as_bytes());
        out.push(b'\n');
        out.extend_from_slice(path.as_bytes());
        out.push(b'\n');
        out.extend_from_slice(ts.as_bytes());
        out.push(b'\n');
        out.extend_from_slice(nonce.as_bytes());
        out.push(b'\n');
        crate::push_hex_lower(digest.as_slice(), &mut out);
        f(&out)
    }
}

/// Sign one request as `node`.
pub fn sign_request(
    key: &SigningKey,
    node: &str,
    method: &str,
    path: &str,
    body: &[u8],
    now_ms: u64,
) -> SignedHeaders {
    let ts = now_ms.to_string();
    let nonce = crate::random_hex(16);
    let signature = with_message(node, method, path, &ts, &nonce, body, |msg| key.sign(msg));
    SignedHeaders { node: node.to_owned(), ts, nonce, sig: crate::b64::encode_url(&signature) }
}

/// Fixed-size inline `(node, nonce)` replay key (`node` is 1..=64 bytes,
/// `nonce` is 32 ASCII hex bytes) so verification allocates zero heap memory.
#[derive(Clone, Copy, PartialEq, Eq)]
struct NonceKey {
    node_len: u8,
    node: [u8; 64],
    nonce: [u8; 32],
}

impl NonceKey {
    fn from_parts(node: &str, nonce: &str) -> Option<Self> {
        let node_bytes = node.as_bytes();
        let nonce_bytes = nonce.as_bytes();
        if node_bytes.is_empty() || node_bytes.len() > 64 || nonce_bytes.len() != 32 {
            return None;
        }
        let mut node_buf = [0u8; 64];
        node_buf.get_mut(..node_bytes.len())?.copy_from_slice(node_bytes);
        let mut nonce_buf = [0u8; 32];
        nonce_buf.copy_from_slice(nonce_bytes);
        Some(Self {
            node_len: u8::try_from(node_bytes.len()).ok()?,
            node: node_buf,
            nonce: nonce_buf,
        })
    }
}

impl Hash for NonceKey {
    fn hash<H: Hasher>(&self, state: &mut H) {
        let len = usize::from(self.node_len);
        self.node_len.hash(state);
        if let Some(active) = self.node.get(..len) {
            state.write(active);
        }
        state.write(&self.nonce);
    }
}

/// Checks signatures and remembers nonces.
#[derive(Default)]
pub struct Verifier {
    seen: HashSet<NonceKey>,
    order: VecDeque<(u64, NonceKey)>,
}

impl Verifier {
    pub fn new() -> Self {
        Self::default()
    }

    /// Verify `headers` against `public` for this request. A request that
    /// fails any check leaves no trace, so it cannot burn a genuine nonce.
    pub fn verify(
        &mut self,
        public: &[u8; 32],
        headers: &SignedHeaders,
        method: &str,
        path: &str,
        body: &[u8],
        now_ms: u64,
    ) -> Result<(), SignError> {
        if headers.nonce.len() != 32 || !headers.nonce.bytes().all(|byte| byte.is_ascii_hexdigit())
        {
            return Err(SignError::Malformed);
        }
        if headers.node.is_empty() || headers.node.len() > 64 {
            return Err(SignError::Malformed);
        }
        let ts: u64 = headers.ts.parse().map_err(|_| SignError::Malformed)?;
        if ts.abs_diff(now_ms) > MAX_SKEW_MS {
            return Err(SignError::Clock);
        }
        if headers.sig.len() != SIG_B64_LEN {
            return Err(SignError::Malformed);
        }
        let mut sig_buf = [0u8; 66];
        let sig_len =
            crate::b64::decode_url_slice(&headers.sig, &mut sig_buf).ok_or(SignError::Malformed)?;
        if sig_len != 64 {
            return Err(SignError::Malformed);
        }
        let sig_slice = sig_buf.get(..64).ok_or(SignError::Malformed)?;
        let ok = with_message(
            &headers.node,
            method,
            path,
            &headers.ts,
            &headers.nonce,
            body,
            |signed| verify(public, signed, sig_slice),
        );
        if !ok {
            return Err(SignError::BadSignature);
        }
        self.prune(now_ms);
        let key =
            NonceKey::from_parts(&headers.node, &headers.nonce).ok_or(SignError::Malformed)?;
        if !self.seen.insert(key) {
            return Err(SignError::Replay);
        }
        self.order.push_back((now_ms, key));
        Ok(())
    }

    fn prune(&mut self, now_ms: u64) {
        while let Some((at, key)) = self.order.front() {
            if now_ms.saturating_sub(*at) > NONCE_TTL_MS || self.order.len() > MAX_NONCES {
                let key = *key;
                self.seen.remove(&key);
                self.order.pop_front();
            } else {
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn with_message_matches_reference_for_stack_and_heap_paths() {
        let body = b"hello world";
        let expected_hash = hex::encode(Sha256::digest(body));
        let nonce = "a".repeat(32);
        for path in ["/v1/netmap".to_owned(), format!("/v1/{}", "p".repeat(600))] {
            let expected = format!("weft-v1\nnode1\nPOST\n{path}\n12345\n{nonce}\n{expected_hash}");
            let actual =
                with_message("node1", "POST", &path, "12345", &nonce, body, |m| m.to_vec());
            assert_eq!(actual, expected.into_bytes());
        }
    }

    #[test]
    fn verifier_accepts_64_byte_node_and_rejects_65_byte_node() {
        let key = SigningKey::from_seed([0x44u8; 32]);
        let mut verifier = Verifier::new();
        let node64 = "n".repeat(64);
        let h64 = sign_request(&key, &node64, "GET", "/v1/netmap", b"", 100_000);
        verifier.verify(&key.public(), &h64, "GET", "/v1/netmap", b"", 100_000).unwrap();
        assert_eq!(
            verifier.verify(&key.public(), &h64, "GET", "/v1/netmap", b"", 100_000),
            Err(SignError::Replay)
        );
        let node65 = "n".repeat(65);
        let h65 = sign_request(&key, &node65, "GET", "/v1/netmap", b"", 100_000);
        assert_eq!(
            verifier.verify(&key.public(), &h65, "GET", "/v1/netmap", b"", 100_000),
            Err(SignError::Malformed)
        );
    }
}
