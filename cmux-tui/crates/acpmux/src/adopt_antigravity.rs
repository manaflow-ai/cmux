//! Clone-on-adopt for Antigravity Desktop conversations (`~/.gemini/antigravity`) into the
//! Antigravity CLI store (`~/.gemini/antigravity-cli`).
//!
//! Antigravity Desktop and `agy acp` share an identical SQLite conversation schema
//! (`conversations/<id>.db`) and artifact directory (`brain/<id>/`), but live in separate
//! directories. Adopting a Desktop conversation clones it once into the CLI store:
//!
//! - The Desktop store (`source_store`) is strictly read-only and never mutated.
//! - The SQLite database is backed up online via `rusqlite::backup::Backup` into a `0600`
//!   staging file inside `<dest_store>/conversations/` and published atomically without
//!   overwriting an existing CLI conversation.
//! - `brain/<id>` (when present) is cloned into a staging directory inside `<dest_store>/brain/`
//!   using APFS `clonefile(2)` on macOS (falling back to regular file copy elsewhere) and
//!   renamed into place so both copies are independent on disk.
//! - Symlinks in the source store paths or inside `brain/<id>` are refused to prevent symlink
//!   traversal.

use rusqlite::{Connection, OpenFlags};
use std::fs::{self, OpenOptions};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::time::Duration;

const SQLITE_HEADER: &[u8; 16] = b"SQLite format 3\0";
const BACKUP_PAGES_PER_STEP: i32 = 256;
const BACKUP_STEP_PAUSE: Duration = Duration::from_millis(5);
const BUSY_TIMEOUT: Duration = Duration::from_secs(10); // timeout: SQLite busy wait while the Desktop app holds the conversation db lock
const MAX_BRAIN_DEPTH: usize = 64;

/// Result of cloning an Antigravity Desktop conversation into the CLI store.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CloneOutcome {
    /// Cloned from the Desktop store into the CLI store.
    Cloned { db: PathBuf, brain_cloned: bool },
    /// The CLI store already contained `conversations/<id>.db`; left untouched.
    AlreadyPresent { db: PathBuf },
}

impl CloneOutcome {
    /// Path to the conversation database in the CLI store.
    pub fn db(&self) -> &Path {
        match self {
            Self::Cloned { db, .. } | Self::AlreadyPresent { db } => db,
        }
    }
}

/// Looks up `<store>/conversations/<id>.db` without mutating `store`, refusing symlinks or
/// non-regular paths.
pub fn find_conversation_db(store: &Path, id: &str) -> Result<Option<PathBuf>, String> {
    if !crate::adopt::is_bare_id(id) {
        return Err(format!("agentSessionId {id:?} is not a session id"));
    }
    let conversations = store.join("conversations");
    match fs::symlink_metadata(&conversations) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(format!(
                    "refusing to read symlinked antigravity conversations directory {}",
                    conversations.display()
                ));
            }
            if !meta.file_type().is_dir() {
                return Err(format!(
                    "antigravity conversations path is not a directory: {}",
                    conversations.display()
                ));
            }
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => {
            return Err(format!(
                "cannot inspect antigravity conversations directory {}: {e}",
                conversations.display()
            ));
        }
    }

    let db = conversations.join(format!("{id}.db"));
    match fs::symlink_metadata(&db) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(format!(
                    "refusing to read symlinked antigravity conversation database {}",
                    db.display()
                ));
            }
            if !meta.file_type().is_file() {
                return Err(format!(
                    "antigravity conversation database is not a regular file: {}",
                    db.display()
                ));
            }
            let store_real = fs::canonicalize(store).map_err(|e| {
                format!("cannot resolve antigravity store {}: {e}", store.display())
            })?;
            let db_real = fs::canonicalize(&db).map_err(|e| {
                format!("cannot resolve antigravity conversation database {}: {e}", db.display())
            })?;
            if !db_real.starts_with(&store_real) {
                return Err(format!(
                    "antigravity conversation database {} escapes store {}",
                    db.display(),
                    store.display()
                ));
            }
            Ok(Some(db))
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(e) => {
            Err(format!("cannot inspect antigravity conversation database {}: {e}", db.display()))
        }
    }
}

/// Clones Antigravity conversation `id` from `source_store` (Desktop) into `dest_store` (CLI)
/// if `dest_store/conversations/<id>.db` does not already exist.
///
/// Never modifies `source_store`.
pub fn clone_desktop_conversation(
    source_store: &Path,
    dest_store: &Path,
    id: &str,
) -> Result<CloneOutcome, String> {
    if !crate::adopt::is_bare_id(id) {
        return Err(format!("agentSessionId {id:?} is not a session id"));
    }

    // Fast path: if the CLI store already holds this conversation, preserve it untouched.
    let dest_conversations = dest_store.join("conversations");
    check_optional_dir(&dest_conversations, "destination antigravity conversations directory")?;
    let dest_db = dest_conversations.join(format!("{id}.db"));
    match fs::symlink_metadata(&dest_db) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(format!(
                    "destination antigravity conversation path is not a regular file: {}",
                    dest_db.display()
                ));
            }
            return Ok(CloneOutcome::AlreadyPresent { db: dest_db });
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => {
            return Err(format!(
                "cannot inspect destination antigravity conversation {}: {e}",
                dest_db.display()
            ));
        }
    }

    let source_real = fs::canonicalize(source_store).map_err(|e| {
        format!("cannot access antigravity desktop store {}: {e}", source_store.display())
    })?;
    if !source_real.is_dir() {
        return Err(format!(
            "antigravity desktop store is not a directory: {}",
            source_store.display()
        ));
    }
    if fs::canonicalize(dest_store).ok().as_deref() == Some(source_real.as_path()) {
        return Err(format!("no antigravity session {id}"));
    }

    let Some(source_db) = find_conversation_db(source_store, id)? else {
        return Err(format!(
            "antigravity desktop conversation {id} database not found in {}",
            source_store.display()
        ));
    };
    validate_sqlite_header(&source_db, id)?;
    let wal_exists = check_optional_sidecar(&source_db, "-wal")?;
    let shm_exists = check_optional_sidecar(&source_db, "-shm")?;

    // Validate source brain paths before writing anything into dest_store.
    let source_brain_root = source_store.join("brain");
    let source_brain = if check_optional_dir(&source_brain_root, "antigravity brain directory")? {
        let dir = source_brain_root.join(id);
        check_optional_dir(&dir, "antigravity conversation brain directory")?.then_some(dir)
    } else {
        None
    };

    // Ensure `<dest_store>/conversations` exists and is a real directory.
    fs::create_dir_all(&dest_conversations).map_err(|e| {
        format!(
            "cannot create antigravity conversations directory {}: {e}",
            dest_conversations.display()
        )
    })?;
    check_optional_dir(&dest_conversations, "destination antigravity conversations directory")?;

    let nonce = uuid::Uuid::now_v7();
    let staging_db = dest_conversations.join(format!(".{id}.clone-{nonce}.tmp"));
    let mut db_guard = StagedDbGuard::new(staging_db.clone());
    create_private_file(&staging_db)?;
    backup_sqlite_read_only(
        &source_db,
        wal_exists,
        shm_exists,
        &staging_db,
        &dest_conversations,
        id,
        nonce,
    )?;
    set_private_permissions(&staging_db)?;
    remove_sqlite_sidecars(&staging_db);

    // Stage `brain/<id>` (when present in Desktop and absent in CLI) before publishing the DB
    // so symlink or I/O failures leave neither the DB nor brain half-published.
    let dest_brain_root = dest_store.join("brain");
    let dest_brain = dest_brain_root.join(id);
    let mut brain_guard: Option<StagedDirGuard> = None;
    if let Some(src_brain) = &source_brain {
        check_optional_dir(&dest_brain_root, "destination antigravity brain directory")?;
        match fs::symlink_metadata(&dest_brain) {
            Ok(meta) if meta.file_type().is_dir() && !meta.file_type().is_symlink() => {
                // Already present in CLI store; leave untouched.
            }
            Ok(_) => {
                return Err(format!(
                    "destination antigravity brain path is not a directory: {}",
                    dest_brain.display()
                ));
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                fs::create_dir_all(&dest_brain_root).map_err(|e| {
                    format!(
                        "cannot create antigravity brain directory {}: {e}",
                        dest_brain_root.display()
                    )
                })?;
                let staging_brain = dest_brain_root.join(format!(".{id}.clone-{nonce}.tmp"));
                let guard = StagedDirGuard::new(staging_brain.clone());
                fs::create_dir(&staging_brain).map_err(|e| {
                    format!(
                        "cannot create staging brain directory {}: {e}",
                        staging_brain.display()
                    )
                })?;
                clone_dir_tree(src_brain, &staging_brain, 0)?;
                brain_guard = Some(guard);
            }
            Err(e) => {
                return Err(format!(
                    "cannot inspect destination antigravity brain directory {}: {e}",
                    dest_brain.display()
                ));
            }
        }
    }

    // Publish brain first (if staged), then atomically publish the DB without overwriting.
    let mut brain_cloned = false;
    if let Some(mut guard) = brain_guard {
        match fs::rename(&guard.path, &dest_brain) {
            Ok(()) => {
                guard.disarm();
                brain_cloned = true;
            }
            Err(_) if fs::symlink_metadata(&dest_brain).is_ok() => {
                // Another adopt published brain/<id> first; drop guard cleans up our staging dir.
            }
            Err(e) => {
                return Err(format!(
                    "failed to publish cloned antigravity brain directory {}: {e}",
                    dest_brain.display()
                ));
            }
        }
    }

    match publish_without_clobber(&staging_db, &dest_db) {
        Ok(PublishResult::Published) => {
            db_guard.disarm();
            Ok(CloneOutcome::Cloned { db: dest_db, brain_cloned })
        }
        Ok(PublishResult::AlreadyExists) => Ok(CloneOutcome::AlreadyPresent { db: dest_db }),
        Err(e) => {
            if brain_cloned {
                let _ = fs::remove_dir_all(&dest_brain);
            }
            Err(format!("failed to publish cloned antigravity conversation {id}: {e}"))
        }
    }
}

pub(crate) fn backup_conversation_db_to(
    source_store: &Path,
    id: &str,
    dest_db: &Path,
    max_bytes: u64,
) -> Result<bool, String> {
    let Some(src) = find_conversation_db(source_store, id)? else { return Ok(false) };
    let (wal, shm) = (check_optional_sidecar(&src, "-wal")?, check_optional_sidecar(&src, "-shm")?);
    let len = |p: &Path| fs::symlink_metadata(p).map_err(|e| e.to_string()).map(|m| m.len());
    let wal_len = if wal { len(&sidecar_path(&src, "-wal"))? } else { 0 };
    if len(&src)?.saturating_add(wal_len) > max_bytes {
        return Err(format!("antigravity db {id} exceeds {max_bytes} bytes"));
    }
    validate_sqlite_header(&src, id)?;
    let (parent, nonce) =
        (dest_db.parent().ok_or("destination db has no parent")?, uuid::Uuid::now_v7());
    let staging = parent.join(format!(".{id}.export-{nonce}.tmp"));
    let mut guard = StagedDbGuard::new(staging.clone());
    create_private_file(&staging)?;
    backup_sqlite_read_only(&src, wal, shm, &staging, parent, id, nonce)?;
    set_private_permissions(&staging)?;
    remove_sqlite_sidecars(&staging);
    if len(&staging)? > max_bytes {
        return Err(format!("exported db {id} exceeds {max_bytes} bytes"));
    }
    fs::rename(&staging, dest_db).map_err(|e| e.to_string())?;
    guard.disarm();
    Ok(true)
}

fn check_optional_dir(path: &Path, label: &str) -> Result<bool, String> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(format!("refusing to use symlinked {label}: {}", path.display()));
            }
            if !meta.file_type().is_dir() {
                return Err(format!("{label} is not a directory: {}", path.display()));
            }
            Ok(true)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(format!("cannot inspect {label} {}: {e}", path.display())),
    }
}

fn check_optional_sidecar(db: &Path, suffix: &str) -> Result<bool, String> {
    let sidecar = sidecar_path(db, suffix);
    match fs::symlink_metadata(&sidecar) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(format!(
                    "refusing to read symlinked SQLite sidecar {}",
                    sidecar.display()
                ));
            }
            if !meta.file_type().is_file() {
                return Err(format!("SQLite sidecar is not a regular file: {}", sidecar.display()));
            }
            Ok(true)
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(format!("cannot inspect SQLite sidecar {}: {e}", sidecar.display())),
    }
}

fn validate_sqlite_header(path: &Path, id: &str) -> Result<(), String> {
    let mut header = [0u8; 16];
    let mut file = crate::native::antigravity::open_nofollow_read(path).map_err(|e| {
        format!("cannot open antigravity conversation {id} database {}: {e}", path.display())
    })?;
    if file.read_exact(&mut header).is_err() || &header != SQLITE_HEADER {
        return Err(format!(
            "antigravity desktop conversation {id} is not a valid SQLite database: {}",
            path.display()
        ));
    }
    Ok(())
}

/// Opens `source_db` without mutating the source directory and runs `rusqlite::backup::Backup`
/// into `staging_db`.
fn backup_sqlite_read_only(
    source_db: &Path,
    wal_exists: bool,
    shm_exists: bool,
    staging_db: &Path,
    staging_parent: &Path,
    id: &str,
    nonce: uuid::Uuid,
) -> Result<(), String> {
    let mut dst_conn = Connection::open_with_flags(
        staging_db,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| format!("failed to open staging antigravity database: {e}"))?;

    let backup_result = match (wal_exists, shm_exists) {
        (true, true) => {
            // Live WAL store (e.g. Desktop currently holds it open): open read-only with
            // `query_only=1` so SQLite reads a consistent WAL snapshot without mutating Desktop.
            let src_conn = Connection::open_with_flags(
                source_db,
                OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )
            .map_err(|e| format!("failed to open antigravity desktop database {id}: {e}"))?;
            configure_read_only(&src_conn, id)?;
            run_backup(&src_conn, &mut dst_conn, id)
        }
        (true, false) => {
            // An uncheckpointed `-wal` without `-shm`: opening it in place would make SQLite
            // create `-shm` in the Desktop directory. Copy `.db` + `.db-wal` into a temporary
            // directory inside the CLI store and run SQLite recovery + backup there.
            let wal_stage_dir = staging_parent.join(format!(".{id}.wal-stage-{nonce}.tmp"));
            let _wal_guard = StagedDirGuard::new(wal_stage_dir.clone());
            fs::create_dir(&wal_stage_dir)
                .map_err(|e| format!("cannot create temporary WAL recovery directory: {e}"))?;
            let staged_src_db = wal_stage_dir.join(format!("{id}.db"));
            let staged_src_wal = sidecar_path(&staged_src_db, "-wal");
            fs::copy(source_db, &staged_src_db).map_err(|e| {
                format!("failed to copy antigravity desktop database {id} for WAL recovery: {e}")
            })?;
            fs::copy(sidecar_path(source_db, "-wal"), &staged_src_wal).map_err(|e| {
                format!("failed to copy antigravity desktop WAL {id} for recovery: {e}")
            })?;
            let src_conn = Connection::open_with_flags(
                &staged_src_db,
                OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
            )
            .map_err(|e| format!("failed to open staged WAL database {id}: {e}"))?;
            src_conn
                .busy_timeout(BUSY_TIMEOUT)
                .map_err(|e| format!("failed to configure staged WAL database {id}: {e}"))?;
            run_backup(&src_conn, &mut dst_conn, id)
        }
        (false, _) => {
            // No `-wal` present: open with `immutable=1` so SQLite creates zero lock, journal,
            // or `-shm` files in the Desktop store.
            let uri = sqlite_uri(source_db, "immutable=1");
            let src_conn = Connection::open_with_flags(
                uri,
                OpenFlags::SQLITE_OPEN_READ_ONLY
                    | OpenFlags::SQLITE_OPEN_NO_MUTEX
                    | OpenFlags::SQLITE_OPEN_URI,
            )
            .map_err(|e| format!("failed to open antigravity desktop database {id}: {e}"))?;
            configure_read_only(&src_conn, id)?;
            run_backup(&src_conn, &mut dst_conn, id)
        }
    };

    backup_result?;
    dst_conn
        .close()
        .map_err(|(_, e)| format!("failed to close staged antigravity database {id}: {e}"))?;
    Ok(())
}

fn configure_read_only(conn: &Connection, id: &str) -> Result<(), String> {
    conn.busy_timeout(BUSY_TIMEOUT)
        .map_err(|e| format!("failed to set busy timeout on antigravity database {id}: {e}"))?;
    conn.pragma_update(None, "query_only", true)
        .map_err(|e| format!("failed to set query_only on antigravity database {id}: {e}"))?;
    Ok(())
}

fn run_backup(src: &Connection, dst: &mut Connection, id: &str) -> Result<(), String> {
    let backup = rusqlite::backup::Backup::new(src, dst)
        .map_err(|e| format!("failed to start sqlite backup for antigravity session {id}: {e}"))?;
    backup
        .run_to_completion(BACKUP_PAGES_PER_STEP, BACKUP_STEP_PAUSE, None)
        .map_err(|e| format!("failed to back up antigravity conversation {id}: {e}"))?;
    Ok(())
}

/// `file:<percent-encoded path>?<query>` (`file:///C:/x` on Windows).
pub(crate) fn sqlite_uri(path: &Path, query: &str) -> String {
    let text = path.to_string_lossy().replace('\\', "/");
    let mut uri = String::from("file:");
    if !text.starts_with('/') {
        uri.push_str("///");
    }
    for byte in text.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'/' | b'.' | b'-' | b'_' | b'~' | b':') {
            uri.push(char::from(byte));
        } else {
            uri.push_str(&format!("%{byte:02X}"));
        }
    }
    uri.push('?');
    uri.push_str(query);
    uri
}

fn sidecar_path(db: &Path, suffix: &str) -> PathBuf {
    let mut name = db.as_os_str().to_owned();
    name.push(suffix);
    PathBuf::from(name)
}

pub(crate) fn remove_sqlite_sidecars(db: &Path) {
    for suffix in ["-wal", "-shm", "-journal"] {
        let p = sidecar_path(db, suffix);
        if fs::symlink_metadata(&p).is_ok_and(|m| m.file_type().is_file()) {
            let _ = crate::home_fs::remove_file(&p);
        }
    }
}

fn create_private_file(path: &Path) -> Result<(), String> {
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    opts.open(path).map_err(|e| format!("cannot create staging file {}: {e}", path.display()))?;
    Ok(())
}

fn set_private_permissions(path: &Path) -> Result<(), String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o600))
            .map_err(|e| format!("cannot set 0600 permissions on {}: {e}", path.display()))?;
    }
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

enum PublishResult {
    Published,
    AlreadyExists,
}

/// Atomically publishes `staging` at `dest` without overwriting an existing `dest`.
fn publish_without_clobber(staging: &Path, dest: &Path) -> io::Result<PublishResult> {
    match fs::hard_link(staging, dest) {
        Ok(()) => {
            let _ = fs::remove_file(staging);
            Ok(PublishResult::Published)
        }
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => Ok(PublishResult::AlreadyExists),
        Err(e) if is_hardlink_unsupported(&e) => {
            if fs::symlink_metadata(dest).is_ok() {
                return Ok(PublishResult::AlreadyExists);
            }
            fs::rename(staging, dest)?;
            Ok(PublishResult::Published)
        }
        Err(e) => Err(e),
    }
}

fn is_hardlink_unsupported(err: &io::Error) -> bool {
    if matches!(err.kind(), io::ErrorKind::Unsupported | io::ErrorKind::PermissionDenied) {
        return true;
    }
    #[cfg(unix)]
    {
        err.raw_os_error().is_some_and(|code| {
            code == libc::EOPNOTSUPP
                || code == libc::ENOTSUP
                || code == libc::EXDEV
                || code == libc::EPERM
        })
    }
    #[cfg(not(unix))]
    {
        false
    }
}

/// Recursively clones `src` into an empty `dst` directory, refusing symlinks at any depth.
fn clone_dir_tree(src: &Path, dst: &Path, depth: usize) -> Result<(), String> {
    if depth > MAX_BRAIN_DEPTH {
        return Err(format!(
            "antigravity brain directory exceeds maximum nesting depth ({MAX_BRAIN_DEPTH}): {}",
            src.display()
        ));
    }
    let entries = fs::read_dir(src)
        .map_err(|e| format!("cannot read antigravity brain directory {}: {e}", src.display()))?;
    for entry in entries {
        let entry = entry.map_err(|e| {
            format!("cannot read entry in antigravity brain directory {}: {e}", src.display())
        })?;
        let file_type = entry
            .file_type()
            .map_err(|e| format!("cannot inspect entry {}: {e}", entry.path().display()))?;
        let src_path = entry.path();
        let dst_path = dst.join(entry.file_name());
        if file_type.is_symlink() {
            return Err(format!(
                "refusing to clone symlink inside antigravity brain directory: {}",
                src_path.display()
            ));
        } else if file_type.is_dir() {
            fs::create_dir(&dst_path).map_err(|e| {
                format!("cannot create brain subdirectory {}: {e}", dst_path.display())
            })?;
            clone_dir_tree(&src_path, &dst_path, depth + 1)?;
        } else if file_type.is_file() {
            clone_file(&src_path, &dst_path).map_err(|e| {
                format!(
                    "cannot clone antigravity brain file {} to {}: {e}",
                    src_path.display(),
                    dst_path.display()
                )
            })?;
        }
        // Sockets, FIFOs, and device nodes are skipped.
    }
    Ok(())
}

/// Clones one regular file using APFS `clonefile(2)` on macOS (independent inode, CoW extents),
/// falling back to `std::fs::copy` on other platforms or filesystems.
fn clone_file(from: &Path, to: &Path) -> io::Result<()> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        const CLONE_NOFOLLOW: u32 = 0x0001;
        if let (Ok(src), Ok(dst)) =
            (CString::new(from.as_os_str().as_bytes()), CString::new(to.as_os_str().as_bytes()))
        {
            // SAFETY: both pointers are valid NUL-terminated C strings alive for the call.
            if unsafe { libc::clonefile(src.as_ptr(), dst.as_ptr(), CLONE_NOFOLLOW) } == 0 {
                return Ok(());
            }
        }
    }
    fs::copy(from, to).map(|_| ())
}

struct StagedDbGuard {
    path: PathBuf,
    armed: bool,
}

impl StagedDbGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for StagedDbGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_file(&self.path);
            remove_sqlite_sidecars(&self.path);
        }
    }
}

struct StagedDirGuard {
    path: PathBuf,
    armed: bool,
}

impl StagedDirGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for StagedDirGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_dir_all(&self.path);
        }
    }
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "adopt_antigravity_tests.rs"]
mod tests;
