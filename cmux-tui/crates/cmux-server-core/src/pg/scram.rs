//! App passwords for user mode (server.md 8.3): a random 32-byte secret, its
//! SCRAM-SHA-256 verifier for `CREATE ROLE … PASSWORD`, and the pgpass line.

use std::fmt::Write as _;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};

use super::{AppDb, DbMode, SHARED_DATABASE};

type HmacSha256 = Hmac<Sha256>;

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

/// Iterations Postgres itself uses (`scram_iterations` default).
pub const SCRAM_ITERATIONS: u32 = 4096;

/// The password text for 32 random bytes from the caller: lowercase hex, so
/// it needs no SASLprep and no pgpass escaping.
pub fn password_from_random(bytes: &[u8; 32]) -> String {
    let mut buf = [b'0'; 64];
    for (pair, &b) in buf.chunks_exact_mut(2).zip(bytes.iter()) {
        if let [hi, lo] = pair {
            *hi = HEX_LOWER.get(usize::from(b >> 4)).copied().unwrap_or(b'0');
            *lo = HEX_LOWER.get(usize::from(b & 0x0f)).copied().unwrap_or(b'0');
        }
    }
    std::str::from_utf8(&buf).unwrap_or_default().to_owned()
}

/// PBKDF2-HMAC-SHA-256 with one output block (RFC 5802 `Hi`).
fn hi(password: &[u8], salt: &[u8], iterations: u32) -> Option<[u8; 32]> {
    let base = HmacSha256::new_from_slice(password).ok()?;
    let mut mac = base.clone();
    mac.update(salt);
    mac.update(&1u32.to_be_bytes());
    let mut u: [u8; 32] = mac.finalize().into_bytes().into();
    let mut out = u;
    for _ in 1..iterations {
        let mut iter_mac = base.clone();
        iter_mac.update(&u);
        u = iter_mac.finalize().into_bytes().into();
        for (o, x) in out.iter_mut().zip(u.iter()) {
            *o ^= x;
        }
    }
    Some(out)
}

/// The verifier Postgres stores for `password` (RFC 7677):
/// `SCRAM-SHA-256$<iterations>:<salt>$<StoredKey>:<ServerKey>`.
/// `salt` comes from the caller's random source. `password` must be ASCII
/// without control characters (SASLprep is then the identity), which
/// [`password_from_random`] guarantees.
pub fn scram_verifier(password: &str, salt: &[u8; 16], iterations: u32) -> Option<String> {
    if iterations == 0 || !password.bytes().all(|b| (0x20..0x7f).contains(&b)) {
        return None;
    }
    let salted = hi(password.as_bytes(), salt, iterations)?;
    let salted_mac = HmacSha256::new_from_slice(&salted).ok()?;
    let mut client_mac = salted_mac.clone();
    client_mac.update(b"Client Key");
    let client_key: [u8; 32] = client_mac.finalize().into_bytes().into();
    let stored_key = Sha256::digest(client_key);
    let mut server_mac = salted_mac;
    server_mac.update(b"Server Key");
    let server_key: [u8; 32] = server_mac.finalize().into_bytes().into();

    let mut out = String::with_capacity(14 + 10 + 1 + 24 + 1 + 44 + 1 + 44);
    out.push_str("SCRAM-SHA-256$");
    let _ = write!(&mut out, "{iterations}");
    out.push(':');
    STANDARD.encode_string(salt, &mut out);
    out.push('$');
    STANDARD.encode_string(stored_key, &mut out);
    out.push(':');
    STANDARD.encode_string(server_key, &mut out);
    Some(out)
}

fn push_pgpass_escaped(out: &mut String, text: &str) {
    if !text.bytes().any(|b| b == b'\\' || b == b':') {
        out.push_str(text);
        return;
    }
    let mut start = 0;
    for (idx, b) in text.bytes().enumerate() {
        if b == b'\\' || b == b':' {
            if let Some(chunk) = text.get(start..idx) {
                out.push_str(chunk);
            }
            out.push('\\');
            out.push(char::from(b));
            start = idx.saturating_add(1);
        }
    }
    if let Some(tail) = text.get(start..) {
        out.push_str(tail);
    }
}

/// The line for `<state>/postgres/admin.pgpass` (user mode and Windows):
/// any host, port and database (including `replication`), the admin role.
pub fn admin_pgpass_line(password: &str) -> String {
    let mut out = String::with_capacity(
        super::ADMIN_ROLE.len().saturating_add(password.len()).saturating_add(9),
    );
    out.push_str("*:*:*:");
    out.push_str(super::ADMIN_ROLE);
    out.push(':');
    push_pgpass_escaped(&mut out, password);
    out.push('\n');
    out
}

/// The line for `<state>/apps/<app>/pgpass`: any host and port, the app's
/// database and role. Fields escape `\` and `:` as libpq requires.
pub fn pgpass_line(app: &AppDb, password: &str) -> String {
    let id = app.id.as_str();
    let db_len = match app.mode {
        DbMode::Database => id.len().saturating_add(4),
        DbMode::Schema => SHARED_DATABASE.len(),
    };
    let mut out = String::with_capacity(
        db_len.saturating_add(id.len()).saturating_add(password.len()).saturating_add(11),
    );
    out.push_str("*:*:");
    match app.mode {
        DbMode::Database => {
            out.push_str("app_");
            out.push_str(id);
        }
        DbMode::Schema => out.push_str(SHARED_DATABASE),
    }
    out.push_str(":app_");
    out.push_str(id);
    out.push(':');
    push_pgpass_escaped(&mut out, password);
    out.push('\n');
    out
}
