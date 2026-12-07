//! Frontend install-key HMAC-SHA256 verification (`client-hello`) and live client registry
//! (`client.list` / `client.metadata.update` / `client-detached`) matching `cmux-tui`.

use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::broadcast;

const KEY_MAGIC: &str = "cmuxik1";
const CONTEXT: &[u8] = b"cmux-frontend-hello-v1";
const INSTALL_KEY_LEN: usize = 32;
const NONCE_LEN: usize = 32;
const MAX_INSTALL_ID_LEN: usize = 128;

static NONCE_COUNTER: AtomicU64 = AtomicU64::new(1);

/// App install key handed to `cmuxd` over stdin (`--install-key-stdin`).
#[derive(Clone)]
pub struct FrontendKey {
    pub install_id: String,
    key: [u8; INSTALL_KEY_LEN],
}

impl std::fmt::Debug for FrontendKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("FrontendKey")
            .field("install_id", &self.install_id)
            .finish_non_exhaustive()
    }
}

impl FrontendKey {
    /// Parse `cmuxik1 <install_id> <64-hex-key>` (single line).
    pub fn parse(payload: &str) -> Option<Self> {
        let trimmed = payload.trim_end_matches(['\n', '\r']);
        let mut parts = trimmed.split(' ');
        let (Some(KEY_MAGIC), Some(install_id), Some(key_hex), None) =
            (parts.next(), parts.next(), parts.next(), parts.next())
        else {
            return None;
        };
        if !valid_install_id(install_id) {
            return None;
        }
        let key = unhex::<INSTALL_KEY_LEN>(key_hex)?;
        if key.iter().all(|&b| b == 0) {
            return None;
        }
        Some(Self {
            install_id: install_id.to_string(),
            key,
        })
    }

    /// Re-encode into wire stdin payload (`cmuxik1 <install_id> <64-hex>\n`) for forwarding to child.
    pub fn to_payload(&self) -> String {
        format!(
            "{KEY_MAGIC} {} {}\n",
            self.install_id,
            hex_encode(&self.key)
        )
    }
}

/// Sealed typestate machine for `client-hello`:
/// `AwaitingHello -> Challenged -> (Verified | Rejected)` or `AwaitingHello -> (Verified | Rejected)`.
/// Illegal transitions (nonce replay, proof without challenge, re-challenge after completion)
/// are structurally unrepresentable.
#[derive(Debug, Default)]
enum ClientHelloPhase {
    #[default]
    AwaitingHello,
    Challenged {
        connection_id: String,
        install_id: String,
        nonce: [u8; NONCE_LEN],
    },
    Verified {
        connection_id: String,
    },
    Rejected {
        connection_id: String,
    },
}

/// Per-connection typestate wrapper for step 1 -> step 2 of `client-hello`.
#[derive(Debug, Default)]
pub struct ClientHelloState {
    phase: ClientHelloPhase,
}

impl ClientHelloState {
    pub fn is_verified(&self) -> bool {
        matches!(self.phase, ClientHelloPhase::Verified { .. })
    }

    pub fn is_finished(&self) -> bool {
        matches!(
            self.phase,
            ClientHelloPhase::Verified { .. } | ClientHelloPhase::Rejected { .. }
        )
    }

    pub fn connection_id(&self) -> Option<&str> {
        match &self.phase {
            ClientHelloPhase::AwaitingHello => None,
            ClientHelloPhase::Challenged { connection_id, .. }
            | ClientHelloPhase::Verified { connection_id }
            | ClientHelloPhase::Rejected { connection_id } => Some(connection_id.as_str()),
        }
    }
}

/// Daemon-wide install-key verifier for `client-hello`.
#[derive(Debug, Default)]
pub struct ClientHelloAuth {
    install_key: Mutex<Option<FrontendKey>>,
    conn_seq: AtomicU64,
}

impl ClientHelloAuth {
    pub fn new(key: Option<FrontendKey>) -> Self {
        Self {
            install_key: Mutex::new(key),
            conn_seq: AtomicU64::new(1),
        }
    }

    pub fn set_install_key(&self, key: FrontendKey) {
        let mut guard = self.install_key.lock().unwrap_or_else(|e| e.into_inner());
        if guard.is_none() {
            *guard = Some(key);
        }
    }

    pub fn has_install_key(&self) -> bool {
        self.install_key
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
    }

    /// Handle step 1 or step 2 of `client-hello` on a local Unix connection.
    pub fn handle_hello(&self, state: &mut ClientHelloState, msg: &Value) -> Value {
        if let Some(proof) = msg.get("proof").and_then(Value::as_str) {
            let claimed_id = msg.get("install_id").and_then(Value::as_str).unwrap_or("");
            let phase = std::mem::take(&mut state.phase);
            return match phase {
                ClientHelloPhase::Challenged {
                    connection_id,
                    install_id,
                    nonce,
                } => {
                    let verified = {
                        let guard = self.install_key.lock().unwrap_or_else(|e| e.into_inner());
                        guard.as_ref().is_some_and(|fk| {
                            ct_eq(claimed_id.as_bytes(), install_id.as_bytes())
                                && ct_eq(install_id.as_bytes(), fk.install_id.as_bytes())
                                && verify_hello_proof(&fk.key, &install_id, &nonce, proof)
                        })
                    };
                    if verified {
                        state.phase = ClientHelloPhase::Verified {
                            connection_id: connection_id.clone(),
                        };
                        json!({
                            "verified": true,
                            "connection_id": connection_id,
                            "user_origin_allowed": true,
                            "install_id": install_id,
                        })
                    } else {
                        state.phase = ClientHelloPhase::Rejected {
                            connection_id: connection_id.clone(),
                        };
                        json!({
                            "verified": false,
                            "connection_id": connection_id,
                            "user_origin_allowed": false,
                        })
                    }
                }
                ClientHelloPhase::Verified { connection_id } => {
                    state.phase = ClientHelloPhase::Verified {
                        connection_id: connection_id.clone(),
                    };
                    json!({
                        "verified": false,
                        "connection_id": connection_id,
                        "user_origin_allowed": false,
                    })
                }
                ClientHelloPhase::Rejected { connection_id } => {
                    state.phase = ClientHelloPhase::Rejected {
                        connection_id: connection_id.clone(),
                    };
                    json!({
                        "verified": false,
                        "connection_id": connection_id,
                        "user_origin_allowed": false,
                    })
                }
                ClientHelloPhase::AwaitingHello => {
                    let conn_id = "conn-0".to_string();
                    state.phase = ClientHelloPhase::Rejected {
                        connection_id: conn_id.clone(),
                    };
                    json!({
                        "verified": false,
                        "connection_id": conn_id,
                        "user_origin_allowed": false,
                    })
                }
            };
        }

        // Terminal states cannot be re-challenged or downgraded via a second step-1 hello.
        match &state.phase {
            ClientHelloPhase::Verified { connection_id } => {
                return json!({
                    "connection_id": connection_id,
                    "user_origin_allowed": true,
                });
            }
            ClientHelloPhase::Rejected { connection_id } => {
                return json!({
                    "connection_id": connection_id,
                    "user_origin_allowed": false,
                });
            }
            ClientHelloPhase::AwaitingHello | ClientHelloPhase::Challenged { .. } => {}
        }

        let conn_n = self.conn_seq.fetch_add(1, Ordering::Relaxed);
        let conn_id = format!("conn-{conn_n}");

        if let Some(install_id) = msg.get("install_id").and_then(Value::as_str)
            && valid_install_id(install_id)
        {
            let nonce = random_bytes::<NONCE_LEN>();
            state.phase = ClientHelloPhase::Challenged {
                connection_id: conn_id.clone(),
                install_id: install_id.to_string(),
                nonce,
            };
            return json!({
                "connection_id": conn_id,
                "nonce": hex_encode(&nonce),
                "user_origin_allowed": false,
            });
        }

        // On unsigned builds without an install key challenge, local Unix role=main without
        // install_id gets user_origin_allowed only if no install key was configured.
        let allowed = !self.has_install_key();
        state.phase = if allowed {
            ClientHelloPhase::Verified {
                connection_id: conn_id.clone(),
            }
        } else {
            ClientHelloPhase::Rejected {
                connection_id: conn_id.clone(),
            }
        };
        json!({
            "connection_id": conn_id,
            "user_origin_allowed": allowed,
        })
    }
}

/// Record of one active local socket client for `client.list` & `client.metadata.update`.
#[derive(Debug, Clone)]
pub struct ConnectedClient {
    pub id: u64,
    pub name: Option<String>,
    pub client_kind: Option<String>,
    pub transport: &'static str,
    pub connected_at: Instant,
}

/// Live client registry powering `client.list`, `client.metadata.update`, and `client-detached`.
#[derive(Debug)]
pub struct ClientRegistry {
    next_id: AtomicU64,
    clients: Mutex<HashMap<u64, ConnectedClient>>,
    detached_tx: broadcast::Sender<u64>,
}

impl Default for ClientRegistry {
    fn default() -> Self {
        let (detached_tx, _) = broadcast::channel(256);
        Self {
            next_id: AtomicU64::new(1),
            clients: Mutex::new(HashMap::new()),
            detached_tx,
        }
    }
}

impl ClientRegistry {
    pub fn register_unix(&self) -> u64 {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let rec = ConnectedClient {
            id,
            name: None,
            client_kind: None,
            transport: "unix",
            connected_at: Instant::now(),
        };
        self.clients
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(id, rec);
        id
    }

    pub fn unregister(&self, id: u64) {
        let removed = self
            .clients
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&id)
            .is_some();
        if removed {
            let _ = self.detached_tx.send(id);
        }
    }

    pub fn subscribe_detached(&self) -> broadcast::Receiver<u64> {
        self.detached_tx.subscribe()
    }

    pub fn set_info(&self, id: u64, name: Option<String>, kind: Option<Option<String>>) {
        let mut guard = self.clients.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(rec) = guard.get_mut(&id) {
            if let Some(n) = name {
                rec.name = if n.is_empty() { None } else { Some(n) };
            }
            if let Some(k) = kind {
                rec.client_kind = k.filter(|s| !s.is_empty());
            }
        }
    }

    /// Build `cmux.protocol/2` `client.list` result array.
    pub fn list_json(&self, caller_id: u64) -> Value {
        let guard = self.clients.lock().unwrap_or_else(|e| e.into_inner());
        let mut recs: Vec<&ConnectedClient> = guard.values().collect();
        recs.sort_by_key(|c| c.id);
        let items: Vec<Value> = recs
            .into_iter()
            .map(|c| {
                json!({
                    "id": c.id,
                    "self": c.id == caller_id,
                    "transport": c.transport,
                    "name": c.name,
                    "client_kind": c.client_kind,
                    "connected_seconds": c.connected_at.elapsed().as_secs().to_string(),
                })
            })
            .collect();
        Value::Array(items)
    }

    /// Handle `cmux.protocol/2` `client.metadata.update` for `caller_id`.
    pub fn metadata_update(&self, caller_id: u64, params: &Value) -> Value {
        let name = params
            .get("name")
            .and_then(Value::as_str)
            .map(ToString::to_string);
        let kind_patch = params
            .get("kind")
            .map(|v| v.as_str().map(ToString::to_string));
        self.set_info(caller_id, name, kind_patch);
        let guard = self.clients.lock().unwrap_or_else(|e| e.into_inner());
        match guard.get(&caller_id) {
            Some(c) => json!({
                "id": c.id,
                "name": c.name,
                "client_kind": c.client_kind,
                "transport": c.transport,
            }),
            None => json!({ "id": caller_id, "client_kind": Value::Null }),
        }
    }
}

/// Pure RFC 2104 HMAC-SHA256 verification matching `cmux_local_auth::frontend_proof::verify_hello_proof`.
pub fn verify_hello_proof(
    key: &[u8],
    install_id: &str,
    nonce: &[u8; NONCE_LEN],
    proof_hex: &str,
) -> bool {
    if !valid_install_id(install_id) {
        return false;
    }
    let Some(provided) = unhex::<32>(proof_hex) else {
        return false;
    };
    let mut msg = Vec::with_capacity(CONTEXT.len() + install_id.len() + NONCE_LEN + 2);
    msg.extend_from_slice(CONTEXT);
    msg.push(0);
    msg.extend_from_slice(install_id.as_bytes());
    msg.push(0);
    msg.extend_from_slice(nonce);
    let expected = hmac_sha256(key, &msg);
    ct_eq(&expected, &provided)
}

/// Compute RFC 2104 HMAC-SHA256 over `message` with `key`.
pub fn hmac_sha256(key: &[u8], message: &[u8]) -> [u8; 32] {
    let mut k_block = [0u8; 64];
    if key.len() > 64 {
        let hashed = Sha256::digest(key);
        k_block[..32].copy_from_slice(&hashed);
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }
    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= k_block[i];
        opad[i] ^= k_block[i];
    }
    let mut inner = Sha256::new();
    inner.update(ipad);
    inner.update(message);
    let inner_hash = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(opad);
    outer.update(inner_hash);
    outer.finalize().into()
}

pub fn valid_install_id(install_id: &str) -> bool {
    !install_id.is_empty()
        && install_id.len() <= MAX_INSTALL_ID_LEN
        && install_id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

pub fn hex_encode(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(DIGITS[usize::from(b >> 4)] as char);
        out.push(DIGITS[usize::from(b & 0x0f)] as char);
    }
    out
}

fn unhex<const N: usize>(text: &str) -> Option<[u8; N]> {
    let bytes = text.as_bytes();
    if bytes.len() != N * 2 {
        return None;
    }
    let mut out = [0u8; N];
    for (slot, pair) in out.iter_mut().zip(bytes.chunks_exact(2)) {
        *slot = (nibble(pair[0])? << 4) | nibble(pair[1])?;
    }
    Some(out)
}

fn nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub(crate) fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Cryptographically strong random bytes via `/dev/urandom` on Unix, with a SHA-256 counter
/// fallback on platforms where `/dev/urandom` is unavailable.
pub(crate) fn random_bytes<const N: usize>() -> [u8; N] {
    let mut out = [0u8; N];
    #[cfg(unix)]
    {
        use std::io::Read;
        if let Ok(mut f) = std::fs::File::open("/dev/urandom")
            && f.read_exact(&mut out).is_ok()
        {
            return out;
        }
    }
    let mut offset = 0usize;
    while offset < N {
        let ctr = NONCE_COUNTER.fetch_add(1, Ordering::Relaxed);
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        let mut h = Sha256::new();
        h.update(nanos.to_le_bytes());
        h.update(std::process::id().to_le_bytes());
        h.update(ctr.to_le_bytes());
        let digest = h.finalize();
        let take = (N - offset).min(digest.len());
        out[offset..offset + take].copy_from_slice(&digest[..take]);
        offset += take;
    }
    out
}
