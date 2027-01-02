//! SQLite connection opening, timing, UUID, and workspace-registry path/schema
//! constants shared between `cmux-tui-stores` and `cmux-tui-core`.

use std::borrow::Cow;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::Context;
use rusqlite::{Connection, OpenFlags};

/// Prepared statement cache size for workspace registry connections.
pub const REGISTRY_STATEMENT_CACHE_CAPACITY: usize = 128;

/// Current workspace registry SQLite schema version (`workspace_registry::SCHEMA_VERSION`).
pub const WORKSPACE_REGISTRY_SCHEMA_VERSION: i64 = 15;

/// Filename of the workspace registry SQLite database.
pub const WORKSPACE_REGISTRY_FILE: &str = "workspace-registry.sqlite3";

/// Prefix and suffix of staged session-reset deletion directories.
pub const RESET_DIR_HEAD: &str = ".reset-";
pub const RESET_DIR_TAIL: &str = ".deleting";

/// Session writer lock filename inside a session state directory.
pub const SESSION_WRITER_LOCK_FILE: &str = "writer.lock";
pub const TERMINAL_HOST_PUBLICATION_LOCK_FILE: &str = ".publication.lock";

/// Built-in journal producer ids reserved against plugin registration.
pub const AGENT_HOOK_PRODUCER_ID: &str = "agent-hooks";
pub const SHELL_PRODUCER_ID: &str = "shell";

pub fn sqlite_filesystem_path(path: &Path) -> anyhow::Result<Cow<'_, Path>> {
    #[cfg(windows)]
    {
        let parent =
            path.parent().ok_or_else(|| anyhow::anyhow!("workspace state path has no parent"))?;
        let file_name = path
            .file_name()
            .ok_or_else(|| anyhow::anyhow!("workspace state path has no file name"))?;
        let parent = std::fs::canonicalize(parent).context("resolve workspace state directory")?;
        Ok(Cow::Owned(parent.join(file_name)))
    }
    #[cfg(not(windows))]
    {
        Ok(Cow::Borrowed(path))
    }
}

pub fn open_registry_database_with_flags(
    path: &Path,
    flags: OpenFlags,
) -> anyhow::Result<Connection> {
    let path = sqlite_filesystem_path(path)?;
    #[cfg(windows)]
    let connection = Connection::open_with_flags_and_vfs(path.as_ref(), flags, "win32-longpath")?;
    #[cfg(not(windows))]
    let connection = Connection::open_with_flags(path.as_ref(), flags)?;
    connection.set_prepared_statement_cache_capacity(REGISTRY_STATEMENT_CACHE_CAPACITY);
    Ok(connection)
}

pub fn open_registry_database(path: &Path) -> anyhow::Result<Connection> {
    open_registry_database_with_flags(path, OpenFlags::default())
        .map(cmux_tui_util::debug_spans::traced)
}

pub fn open_registry_database_read_only(path: &Path) -> anyhow::Result<Connection> {
    open_registry_database_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)
}

pub fn unix_epoch_ms() -> anyhow::Result<u64> {
    let duration = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .context("system clock is before the Unix epoch")?;
    u64::try_from(duration.as_millis()).context("system clock exceeds journal range")
}

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

#[inline]
fn hex_digit_lower(nibble: u8) -> u8 {
    HEX_LOWER.get(usize::from(nibble & 0x0f)).copied().unwrap_or(b'0')
}

/// Appends `bytes` as lowercase ASCII hex to `out` without intermediate allocations.
pub(crate) fn push_hex_lower(out: &mut String, bytes: &[u8]) {
    out.reserve(bytes.len().saturating_mul(2));
    let mut stack = [0u8; 128];
    for chunk in bytes.chunks(64) {
        for (pair, &byte) in stack.chunks_exact_mut(2).zip(chunk) {
            if let [hi, lo] = pair {
                *hi = hex_digit_lower(byte >> 4);
                *lo = hex_digit_lower(byte & 0x0f);
            }
        }
        if let Some(hex_bytes) = stack.get(..chunk.len().saturating_mul(2))
            && let Ok(text) = std::str::from_utf8(hex_bytes)
        {
            out.push_str(text);
        }
    }
}

/// Encodes `bytes` as lowercase ASCII hex in a single allocation.
pub(crate) fn hex_lower(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len().saturating_mul(2));
    push_hex_lower(&mut out, bytes);
    out
}

pub fn session_storage_component(session: &str) -> String {
    let prefix_cap = if session.is_empty() { 7 } else { session.len().min(48) };
    let mut out = String::with_capacity(prefix_cap.saturating_add(17));
    let mut hash = 0xcbf29ce484222325u64;
    for byte in session.bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x100000001b3);
        if out.len() < 48 {
            if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_') {
                out.push(char::from(byte));
            } else {
                out.push('_');
            }
        }
    }
    if out.is_empty() {
        out.push_str("session");
    }
    out.push('-');
    push_hex_lower(&mut out, &hash.to_be_bytes());
    out
}

fn format_uuid_v4(mut bytes: [u8; 16]) -> String {
    if let Some(b6) = bytes.get_mut(6) {
        *b6 = (*b6 & 0x0f) | 0x40;
    }
    if let Some(b8) = bytes.get_mut(8) {
        *b8 = (*b8 & 0x3f) | 0x80;
    }
    let mut out = [b'-'; 36];
    let mut pos = 0usize;
    for (idx, &byte) in bytes.iter().enumerate() {
        if matches!(idx, 4 | 6 | 8 | 10) {
            pos = pos.saturating_add(1);
        }
        if let Some(slot) = out.get_mut(pos..pos.saturating_add(2))
            && let [hi, lo] = slot
        {
            *hi = hex_digit_lower(byte >> 4);
            *lo = hex_digit_lower(byte & 0x0f);
        }
        pos = pos.saturating_add(2);
    }
    std::str::from_utf8(&out).unwrap_or_default().to_owned()
}

fn fallback_uuid_bytes() -> [u8; 16] {
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{SystemTime, UNIX_EPOCH};

    static COUNTER: AtomicU64 = AtomicU64::new(1);
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
    let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_nanos());
    let pid = u64::from(std::process::id());
    let mix = |mut z: u64| {
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    };
    let nb = nanos.to_le_bytes();
    let nanos_lo = u64::from_le_bytes([nb[0], nb[1], nb[2], nb[3], nb[4], nb[5], nb[6], nb[7]]);
    let nanos_hi =
        u64::from_le_bytes([nb[8], nb[9], nb[10], nb[11], nb[12], nb[13], nb[14], nb[15]]);
    let hi = mix(nanos_lo.wrapping_add(seq.wrapping_mul(0x9E37_79B9_7F4A_7C15)));
    let lo = mix(nanos_hi ^ pid.wrapping_mul(0x9E37_79B9_7F4A_7C15) ^ seq);
    let [a0, a1, a2, a3, a4, a5, a6, a7] = hi.to_le_bytes();
    let [b0, b1, b2, b3, b4, b5, b6, b7] = lo.to_le_bytes();
    [a0, a1, a2, a3, a4, a5, a6, a7, b0, b1, b2, b3, b4, b5, b6, b7]
}

fn uuid_v4_bytes_or_fallback() -> [u8; 16] {
    let mut bytes = [0u8; 16];
    if getrandom::fill(&mut bytes).is_err() {
        bytes = fallback_uuid_bytes();
    }
    bytes
}

pub fn format_prefixed_uuid_v4_compact(prefix: &str, mut bytes: [u8; 16]) -> String {
    if let Some(b6) = bytes.get_mut(6) {
        *b6 = (*b6 & 0x0f) | 0x40;
    }
    if let Some(b8) = bytes.get_mut(8) {
        *b8 = (*b8 & 0x3f) | 0x80;
    }
    let mut out = String::with_capacity(prefix.len().saturating_add(33));
    out.push_str(prefix);
    out.push('_');
    push_hex_lower(&mut out, &bytes);
    out
}

pub fn try_new_prefixed_uuid_v4_compact(prefix: &str) -> anyhow::Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|_| anyhow::anyhow!("operating system randomness unavailable"))?;
    Ok(format_prefixed_uuid_v4_compact(prefix, bytes))
}

pub fn new_prefixed_uuid_v4_compact(prefix: &str) -> String {
    format_prefixed_uuid_v4_compact(prefix, uuid_v4_bytes_or_fallback())
}

pub fn try_new_uuid_v4() -> anyhow::Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|_| anyhow::anyhow!("operating system randomness unavailable"))?;
    Ok(format_uuid_v4(bytes))
}

pub fn new_uuid_v4() -> String {
    format_uuid_v4(uuid_v4_bytes_or_fallback())
}

pub fn hex_sha256(digest: [u8; 32]) -> String {
    hex_lower(&digest)
}

#[cfg(test)]
mod hex_and_uuid_tests {
    use super::*;

    #[test]
    fn format_prefixed_uuid_v4_compact_matches_hyphenless_uuid() {
        let raw = [
            0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66,
            0x77, 0x88,
        ];
        let expected = format!("chk_{}", format_uuid_v4(raw).replace('-', ""));
        assert_eq!(format_prefixed_uuid_v4_compact("chk", raw), expected);
    }

    #[test]
    fn format_uuid_v4_sets_version_and_variant_and_matches_reference() {
        let raw = [
            0x12u8, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66,
            0x77, 0x88,
        ];
        let got = format_uuid_v4(raw);
        assert_eq!(got, "12345678-9abc-4ef0-9122-334455667788");
        assert_eq!(got.len(), 36);
        let generated = new_uuid_v4();
        assert_eq!(generated.len(), 36);
        assert_eq!(generated.as_bytes().get(14), Some(&b'4'));
    }

    #[test]
    fn hex_lower_matches_format_across_chunk_boundaries() {
        let all: Vec<u8> = (0u8..=255).collect();
        for len in [0usize, 1, 12, 16, 32, 63, 64, 65, 127, 128, 129, 256] {
            let slice = all.get(..len).unwrap();
            let expected: String = slice.iter().map(|b| format!("{b:02x}")).collect();
            assert_eq!(hex_lower(slice), expected);
            let mut buf = String::from("pre:");
            push_hex_lower(&mut buf, slice);
            assert_eq!(buf, format!("pre:{expected}"));
        }
    }

    #[test]
    fn session_storage_component_handles_empty_special_and_long_names() {
        assert!(session_storage_component("").starts_with("session-"));
        assert_eq!(session_storage_component("").len(), "session-".len() + 16);
        let special = session_storage_component("a/b:c d");
        assert!(special.starts_with("a_b_c_d-"));
        assert_eq!(special.len(), "a_b_c_d-".len() + 16);
        let long = session_storage_component(&"x".repeat(80));
        assert_eq!(long.len(), 48 + 1 + 16);
    }

    #[test]
    fn conversation_spill_prompt_and_file_of_handle_crlf_and_edges() {
        use crate::conversation_store::spill::{file_of, prompt};
        use sha2::{Digest as _, Sha256};

        let sample = "alpha\r\nbeta\r\n";
        let (hash, name) = file_of(sample);
        let expected = format!("{:x}", Sha256::digest(sample.as_bytes()));
        assert_eq!(hash, expected);
        assert_eq!(name, format!("message-{}.txt", &expected[..12]));

        let rendered = prompt(sample, &name);
        assert!(rendered.contains("(2 lines,"));
        let empty_rendered = prompt("", "message-0.txt");
        assert!(empty_rendered.contains("(0 lines,"));

        // > 80 lines with CRLF ensures O(tail) slice strips \r identically to str::lines()
        let crlf_many: String = (1..=95).map(|n| format!("row-{n}\r\n")).collect();
        let out = prompt(&crlf_many, "message-crlf.txt");
        assert!(out.contains("(95 lines,"));
        assert!(out.contains("[15 lines not shown]"));
        assert!(out.contains("row-1\nrow-2\n"));
        assert!(out.ends_with("row-94\nrow-95\n```"));
    }
}
