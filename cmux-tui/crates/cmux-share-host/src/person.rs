//! The person proof on the device channel: only the person-facing cmux app may GRANT a consent
//! (`consent.set` with `granted: true`, or `null`, which lets signed grants decide again). An
//! agent runs as the same user and can open `device.sock`, so the peer uid alone proves nothing
//! for a grant. A revoke narrows and needs no proof. The scheme is the one the app already
//! speaks to the agent daemon's person line (`AcpmuxPersonLine`), so the app reuses its prover:
//!
//! - The app makes a 32-byte person key per launch and keeps it in memory only.
//! - The share host learns it on one of two paths that an agent cannot take:
//!   - a Team-signed build: `person.enroll {key}` from a peer whose audit token is the signed
//!     cmux app that contains this binary (`cmux_link::app_caller`). A new launch enrolls its
//!     new key, which replaces the old one.
//!   - an unsigned build (DEV, tests): `cmux share-host serve --person-key-fd N` at start only.
//!     A signed build ignores the descriptor (a same-user process could restart serve with
//!     its own key). An unsigned build never takes `person.enroll`.
//! - The key never crosses the socket after enrollment. Each connection gets a random nonce
//!   and connection id (`person.challenge`). `person.prove {proof}` with proof = lowercase hex
//!   HMAC-SHA256(key, "acpmux-person-v1" 0 "unix" 0 nonce 0 connection), compared in constant
//!   time, makes the connection the person's for its whole life. At most
//!   [`PROVES_PER_CONNECTION`] tries per connection.
//! - `person.holds {nonce}` (at most 8 per connection) answers HMAC-SHA256(key, "acpmux-person-holds-v1" 0 instance 0
//!   nonce), so the app can check that the share host holds ITS key before it trusts a
//!   `person.prove` answer (whatever listens on the socket path could answer `person: true`).
//! - On Linux the process becomes not dumpable once it holds a key, so an agent of the same
//!   user cannot read the key from its memory. A signed macOS build runs with the hardened
//!   runtime, which refuses a same-user debugger.

use std::sync::{Mutex, PoisonError};

/// The most `person.prove` requests one connection may send.
pub(crate) const PROVES_PER_CONNECTION: u8 = 8;

/// The person key of this run, when one is enrolled.
static KEY: Mutex<Option<[u8; 32]>> = Mutex::new(None);

/// This run's random instance id (`person.holds` binds to it).
fn instance() -> &'static str {
    static INSTANCE: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    INSTANCE.get_or_init(random_hex)
}

fn random_hex() -> String {
    let mut bytes = [0_u8; 16];
    // A process with no random source must not run a proof it could not make unguessable.
    getrandom::fill(&mut bytes).expect("the system random source");
    hex(&bytes)
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn key() -> Option<[u8; 32]> {
    *KEY.lock().unwrap_or_else(PoisonError::into_inner)
}

fn set_key(key: [u8; 32]) -> Result<(), String> {
    not_dumpable()?;
    *KEY.lock().unwrap_or_else(PoisonError::into_inner) = Some(key);
    Ok(())
}

/// Whether this run holds a person key.
pub(crate) fn keyed() -> bool {
    key().is_some()
}

/// Reads the person key from descriptor `fd` (64 lowercase hex characters, a newline allowed)
/// and closes it. Only an unsigned build takes it; a signed build closes it unread.
#[cfg(unix)]
pub(crate) fn enroll_from_fd(fd: i32) -> Result<(), String> {
    use std::io::Read as _;
    use std::os::fd::FromRawFd as _;
    // SAFETY: the caller hands over `fd`, which nothing else in this process uses; the File
    // owns and closes it.
    let mut file = unsafe { std::fs::File::from_raw_fd(fd) };
    if cmux_link::app_caller::signed_app_build() {
        return Err("a signed build takes the person key only from the signed app".into());
    }
    let mut text = String::new();
    file.by_ref().take(128).read_to_string(&mut text).map_err(|e| e.to_string())?;
    set_key(parse_key(text.trim())?)
}

/// `person.enroll {key}` from a connection whose peer is (`app_peer`) the signed cmux app that
/// contains this binary. Refused everywhere else.
pub(crate) fn enroll(app_peer: bool, key: Option<&str>) -> Result<(), String> {
    if !app_peer {
        return Err("person.enroll is taken only from the signed cmux app".into());
    }
    set_key(parse_key(key.unwrap_or_default())?)
}

fn parse_key(text: &str) -> Result<[u8; 32], String> {
    let refused = || "the person key is not 64 lowercase hex characters".to_owned();
    let lower = |b: u8| b.is_ascii_digit() || (b'a'..=b'f').contains(&b);
    if text.len() != 64 || !text.bytes().all(lower) {
        return Err(refused());
    }
    let mut key = [0_u8; 32];
    for (byte, pair) in key.iter_mut().zip(text.as_bytes().chunks(2)) {
        let pair = std::str::from_utf8(pair).map_err(|_| refused())?;
        *byte = u8::from_str_radix(pair, 16).map_err(|_| refused())?;
    }
    Ok(key)
}

/// HMAC-SHA256(`key`, `label` 0 part 0 part ...), lowercase hex.
fn tagged(key: &[u8; 32], label: &str, parts: &[&str]) -> String {
    let mut message = label.as_bytes().to_vec();
    for part in parts {
        message.push(0);
        message.extend_from_slice(part.as_bytes());
    }
    let key = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, key);
    hex(ring::hmac::sign(&key, &message).as_ref())
}

/// The proof for one connection's challenge (the app's prover computes the same).
pub(crate) fn proof(key: &[u8; 32], nonce: &str, connection: &str) -> String {
    tagged(key, "acpmux-person-v1", &["unix", nonce, connection])
}

/// `person.holds {nonce}`: proof that this run holds the asker's key; None with no key.
fn holds(nonce: &str) -> Option<serde_json::Value> {
    let key = key()?;
    let proof = tagged(&key, "acpmux-person-holds-v1", &[instance(), nonce]);
    Some(serde_json::json!({"instance": instance(), "proof": proof}))
}

fn same(a: &str, b: &str) -> bool {
    a.len() == b.len() && a.bytes().zip(b.bytes()).fold(0_u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

/// One connection's challenge and whether it proved the person.
pub(crate) struct Challenge {
    nonce: String,
    connection: String,
    proves: u8,
    holds: u8,
    proven: bool,
}

impl Challenge {
    pub(crate) fn new() -> Self {
        Self { nonce: random_hex(), connection: random_hex(), proves: 0, holds: 0, proven: false }
    }

    /// `person.challenge`'s answer.
    pub(crate) fn json(&self) -> serde_json::Value {
        serde_json::json!({"nonce": self.nonce, "connection": self.connection,
            "transport": "unix", "instance": instance(), "keyed": keyed()})
    }

    pub(crate) fn proven(&self) -> bool {
        self.proven
    }

    /// `person.holds {nonce}` (at most [`PROVES_PER_CONNECTION`] per connection).
    pub(crate) fn holds(&mut self, nonce: &str) -> Result<serde_json::Value, String> {
        if self.holds >= PROVES_PER_CONNECTION {
            return Err("too many person.holds requests on this connection".into());
        }
        self.holds += 1;
        if nonce.is_empty() || nonce.len() > 256 {
            return Err("nonce must be 1 to 256 characters".into());
        }
        holds(nonce).ok_or_else(|| "no person key is enrolled; open the cmux app".to_owned())
    }

    /// `person.prove {proof}`.
    pub(crate) fn prove(&mut self, proof_hex: &str) -> Result<(), String> {
        if self.proven {
            return Ok(());
        }
        if self.proves >= PROVES_PER_CONNECTION {
            return Err("too many person.prove requests on this connection".into());
        }
        self.proves += 1;
        let key = key().ok_or("no person key is enrolled; open the cmux app")?;
        if !same(&proof(&key, &self.nonce, &self.connection), proof_hex) {
            return Err("the person proof does not match".into());
        }
        self.proven = true;
        Ok(())
    }
}

/// Makes this process not dumpable before it holds a key (Linux); elsewhere nothing to do.
fn not_dumpable() -> Result<(), String> {
    #[cfg(target_os = "linux")]
    {
        // SAFETY: PR_SET_DUMPABLE takes an integer and changes only this process's flag.
        if unsafe { libc::prctl(libc::PR_SET_DUMPABLE, 0, 0, 0, 0) } != 0 {
            return Err(format!("PR_SET_DUMPABLE: {}", std::io::Error::last_os_error()));
        }
    }
    Ok(())
}
