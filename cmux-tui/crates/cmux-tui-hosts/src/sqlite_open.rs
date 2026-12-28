//! SQLite connection opening helpers shared between `diagnostics::disk_usage`
//! and `cmux-tui-core::workspace_registry`.

use std::borrow::Cow;
use std::path::Path;

use rusqlite::{Connection, OpenFlags};

/// Prepared statement cache size for workspace registry connections.
pub const REGISTRY_STATEMENT_CACHE_CAPACITY: usize = 128;

pub fn sqlite_filesystem_path(path: &Path) -> anyhow::Result<Cow<'_, Path>> {
    #[cfg(windows)]
    {
        use anyhow::Context as _;
        let parent =
            path.parent().ok_or_else(|| anyhow::anyhow!("workspace state path has no parent"))?;
        let file_name = path
            .file_name()
            .ok_or_else(|| anyhow::anyhow!("workspace state path has no file name"))?;
        let parent =
            std::fs::canonicalize(parent).context("resolve workspace state directory")?;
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

pub fn open_registry_database_read_only(path: &Path) -> anyhow::Result<Connection> {
    open_registry_database_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)
}
