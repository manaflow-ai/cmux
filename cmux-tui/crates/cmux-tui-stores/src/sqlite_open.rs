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

pub fn session_storage_component(session: &str) -> String {
    let mut readable = String::new();
    let mut hash = 0xcbf29ce484222325u64;
    for byte in session.bytes() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x100000001b3);
        if readable.len() < 48 && (byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_')) {
            readable.push(char::from(byte));
        } else if readable.len() < 48 {
            readable.push('_');
        }
    }
    if readable.is_empty() {
        readable.push_str("session");
    }
    format!("{readable}-{hash:016x}")
}

pub fn try_new_uuid_v4() -> anyhow::Result<String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes)
        .map_err(|_| anyhow::anyhow!("operating system randomness unavailable"))?;
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    Ok(format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        bytes[0],
        bytes[1],
        bytes[2],
        bytes[3],
        bytes[4],
        bytes[5],
        bytes[6],
        bytes[7],
        bytes[8],
        bytes[9],
        bytes[10],
        bytes[11],
        bytes[12],
        bytes[13],
        bytes[14],
        bytes[15]
    ))
}

pub fn new_uuid_v4() -> String {
    try_new_uuid_v4().expect("operating system randomness unavailable")
}

pub fn hex_sha256(digest: [u8; 32]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut encoded = String::with_capacity(64);
    for byte in digest {
        encoded.push(char::from(HEX[usize::from(byte >> 4)]));
        encoded.push(char::from(HEX[usize::from(byte & 0x0f)]));
    }
    encoded
}
