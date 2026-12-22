//! What helper apps save through cmux (plans/cmux-next/helper-instances-DESIGN.md).
//!
//! A helper app is a separate native process cmux shows in panes. It has two
//! scopes of storage: one per tab it shows (an instance, by the durable
//! `tab_` id its `cmux://tab/` link names) and one all its tabs share. Each
//! has JSON values by key and a folder for larger data.
//!
//! `helper-storage.sqlite` beside the session's registry holds the values
//! (the limits and the null-deletes rule are `app.storage`'s,
//! `apps/storage.rs`); the folders are `helper-data/<helper>/shared` and
//! `helper-data/<helper>/<tab id>`. Only the verified cmux app may call the
//! operations (`server/origin_gate.rs`), with the helper's key as the
//! person's approval names it; a helper never names itself.
//!
//! # Lifetime
//!
//! An instance lives while its tab is open or can be reopened. `closed.delete`
//! ends it with the last record that could bring the tab back
//! ([`HelperStorage::retire`]). Any other way a tab becomes unreachable is
//! only marked ([`HelperStorage::sweep`]) and ends after [`ORPHAN_GRACE_MS`],
//! so a bug or an older daemon never deletes state at once. A helper's data
//! goes whole when the person asks ([`HelperStorage::delete`]). A tab of an
//! incognito workspace gets no scope: nothing of it is kept.
//!
//! # The file
//!
//! `PRAGMA user_version` is [`FORMAT_VERSION`]. A file of a newer cmux is refused and
//! left as it is: helpers then keep their values in memory and say so. A file
//! SQLite cannot read is renamed `helper-storage.sqlite.damaged-<unix ms>`,
//! never deleted, and a new one begins; the folders stay.
//!
//! A deleted folder is moved to `helper-data/.trash` at once and emptied on a
//! thread of its own: it can be large, a helper that is quitting can still
//! write in it, and the app's connection waits for the answer.

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::{Map, Value};

use crate::apps::storage::{MAX_KEY_BYTES, MAX_VALUE_BYTES};

/// Advertised in identify: the daemon answers `helper_storage.*`.
pub(crate) const CAPABILITY: &str = "helper-storage-v1";
/// The most the values of one tab may take. They travel inside one message to
/// the helper as its pane opens, and cmux ends a helper that leaves 4 MiB
/// unread: 16 panes at once stay under it.
pub(crate) const MAX_INSTANCE_BYTES: usize = 256 * 1024;
/// The most the values all of a helper's tabs share may take.
pub(crate) const MAX_SHARED_BYTES: usize = 1024 * 1024;
/// How long an instance whose tab nothing can bring back is kept.
pub(crate) const ORPHAN_GRACE_MS: i64 = 30 * 24 * 60 * 60 * 1000;

const DATABASE: &str = "helper-storage.sqlite";
/// The file's format (`cmux-tui/persisted-formats/formats.toml`,
/// `helper-storage`). Raise it for a change an older cmux would misread, with a
/// step in [`prepare`] that brings an older file up to it.
const FORMAT_VERSION: u32 = 1;
const FOLDERS: &str = "helper-data";
/// The instance column of values every tab of a helper shares.
const SHARED: &str = "";
const SHARED_FOLDER: &str = "shared";
/// Deleted folders until their bytes are gone. No helper key: it is never a
/// scope's.
const TRASH: &str = ".trash";

/// Why storage refused: a stable word and a sentence for a person.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Refusal {
    pub reason: &'static str,
    pub message: String,
}

impl Refusal {
    pub(crate) fn new(reason: &'static str, message: impl Into<String>) -> Self {
        Self { reason, message: message.into() }
    }

    fn failed(error: impl std::fmt::Display) -> Self {
        Self::new("storage_failed", format!("helper storage failed: {error}"))
    }
}

/// One scope as a helper gets it.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Contents {
    pub values: Map<String, Value>,
    /// Its folder, made on open; None for a session with no state on disk.
    pub directory: Option<PathBuf>,
}

pub(crate) struct HelperStorage {
    root: Option<PathBuf>,
    /// Opened on first use: most sessions never run a helper.
    connection: Mutex<Option<Connection>>,
    swept: Mutex<bool>,
}

/// A helper's key as the app derives it: `h` and 32 hex digits. It names a
/// folder, so nothing else is taken.
fn is_helper_key(key: &str) -> bool {
    key.strip_prefix('h').is_some_and(is_hex_id)
}

pub(crate) fn is_tab_id(id: &str) -> bool {
    id.strip_prefix("tab_").is_some_and(is_hex_id)
}

fn is_hex_id(text: &str) -> bool {
    text.len() == 32 && text.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
}

fn checked<'a>(helper: &str, tab: Option<&'a str>) -> Result<&'a str, Refusal> {
    if !is_helper_key(helper) {
        return Err(Refusal::new("helper_invalid", "helper must be h and 32 hex digits"));
    }
    match tab {
        None => Ok(SHARED),
        Some(tab) if is_tab_id(tab) => Ok(tab),
        Some(_) => Err(Refusal::new("tab_invalid", "tab must be a tab_ id")),
    }
}

impl HelperStorage {
    /// The storage of the session whose state lives in `root` (None: in
    /// memory). Touches no file until a helper uses it.
    pub(crate) fn new(root: Option<PathBuf>) -> Self {
        Self { root, connection: Mutex::new(None), swept: Mutex::new(false) }
    }

    fn with<T>(
        &self,
        body: impl FnOnce(&mut Connection) -> Result<T, Refusal>,
    ) -> Result<T, Refusal> {
        let mut guard = self.connection.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let connection = match guard.as_mut() {
            Some(connection) => connection,
            None => guard.insert(open_database(self.root.as_deref())?),
        };
        body(connection)
    }

    /// Whether a helper ever saved here: the paths a session without helpers
    /// takes (a cleared history) then open nothing.
    fn exists(&self) -> bool {
        let open =
            self.connection.lock().unwrap_or_else(std::sync::PoisonError::into_inner).is_some();
        open || self
            .root
            .as_ref()
            .is_some_and(|root| root.join(DATABASE).is_file() || root.join(FOLDERS).is_dir())
    }

    /// The values and folder of `helper`'s tab `tab`, or of what its tabs
    /// share. Makes the scope when it is new; later calls change nothing.
    pub(crate) fn open(
        &self,
        helper: &str,
        tab: Option<&str>,
        now_ms: i64,
    ) -> Result<Contents, Refusal> {
        let instance = checked(helper, tab)?;
        let values = self.with(|connection| {
            connection
                .execute(
                    "INSERT INTO scopes(helper, instance, created_ms) VALUES(?1, ?2, ?3)
                     ON CONFLICT(helper, instance) DO UPDATE SET orphaned_ms = NULL",
                    params![helper, instance, now_ms],
                )
                .map_err(Refusal::failed)?;
            read_values(connection, helper, instance)
        })?;
        let directory = match self.folder(helper, instance) {
            Some(folder) => {
                make_private_folder(&folder).map_err(Refusal::failed)?;
                Some(folder)
            }
            None => None,
        };
        Ok(Contents { values, directory })
    }

    /// Applies `changes` (null deletes the key) to a scope [`Self::open`]
    /// made, all or none. A scope deleted meanwhile takes nothing: a stopping
    /// helper's last write never brings removed data back.
    pub(crate) fn write(
        &self,
        helper: &str,
        tab: Option<&str>,
        changes: &Map<String, Value>,
    ) -> Result<(), Refusal> {
        let instance = checked(helper, tab)?;
        let encoded = changes
            .iter()
            .map(|(key, value)| encode(key, value).map(|value| (key.as_str(), value)))
            .collect::<Result<Vec<_>, _>>()?;
        self.with(|connection| {
            let transaction = connection.transaction().map_err(Refusal::failed)?;
            if !scope_exists(&transaction, helper, instance)? {
                return Err(Refusal::new("not_open", "this storage was removed"));
            }
            let mut deleted = false;
            for (key, value) in &encoded {
                deleted |= apply(&transaction, helper, instance, key, value.as_deref())?;
            }
            let limit = if instance == SHARED { MAX_SHARED_BYTES } else { MAX_INSTANCE_BYTES };
            let used: i64 = transaction
                .query_row(
                    "SELECT COALESCE(SUM(LENGTH(CAST(key AS BLOB)) + LENGTH(CAST(value AS BLOB))), 0)
                     FROM entries WHERE helper = ?1 AND instance = ?2",
                    params![helper, instance],
                    |row| row.get(0),
                )
                .map_err(Refusal::failed)?;
            if usize::try_from(used).unwrap_or(usize::MAX) > limit {
                return Err(Refusal::new(
                    "storage_full",
                    format!(
                        "this storage is full ({} KiB); keep larger data in its folder",
                        limit / 1024
                    ),
                ));
            }
            transaction.commit().map_err(Refusal::failed)?;
            if deleted {
                scrub(connection);
            }
            Ok(())
        })
    }

    /// Removes everything `helper` saved: every tab's values and folder, and
    /// what they share.
    pub(crate) fn delete(&self, helper: &str) -> Result<(), Refusal> {
        checked(helper, None)?;
        if !self.exists() {
            return Ok(());
        }
        // A file it may not touch (a newer cmux's) is refused before anything goes.
        self.with(|_| Ok(()))?;
        // Folders first: a failure after them is reported and asked again.
        if let Some(root) = &self.root {
            self.discard(&root.join(FOLDERS).join(helper))?;
        }
        self.with(|connection| {
            let transaction = connection.transaction().map_err(Refusal::failed)?;
            for table in ["entries", "scopes"] {
                transaction
                    .execute(&format!("DELETE FROM {table} WHERE helper = ?1"), [helper])
                    .map_err(Refusal::failed)?;
            }
            transaction.commit().map_err(Refusal::failed)?;
            scrub(connection);
            Ok(())
        })
    }

    /// The closed records of `tabs` are gone: ends the instances of those that
    /// `reachable` says nothing can bring back.
    pub(crate) fn retire(
        &self,
        tabs: &[String],
        reachable: impl Fn(&str) -> anyhow::Result<bool>,
    ) -> Result<(), Refusal> {
        if tabs.is_empty() || !self.exists() {
            return Ok(());
        }
        let known = self.instances()?;
        for (helper, tab, _) in known.iter().filter(|(_, tab, _)| tabs.contains(tab)) {
            if !reachable(tab).map_err(Refusal::failed)? {
                self.end(helper, tab)?;
            }
        }
        Ok(())
    }

    /// Once a run: marks each instance whose tab is not `reachable`, clears
    /// the mark of one that is again, and ends those marked for longer than
    /// [`ORPHAN_GRACE_MS`].
    pub(crate) fn sweep(
        &self,
        now_ms: i64,
        reachable: impl Fn(&str) -> anyhow::Result<bool>,
    ) -> Result<(), Refusal> {
        {
            let mut swept = self.swept.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if *swept || !self.exists() {
                return Ok(());
            }
            *swept = true;
        }
        self.empty_trash();
        self.adopt_folders(now_ms)?;
        for (helper, tab, orphaned_ms) in self.instances()? {
            let reachable = reachable(&tab).map_err(Refusal::failed)?;
            match orphaned_ms {
                Some(since) if !reachable && now_ms.saturating_sub(since) >= ORPHAN_GRACE_MS => {
                    self.end(&helper, &tab)?;
                }
                Some(_) if !reachable => {}
                None if reachable => {}
                _ => self.mark(&helper, &tab, (!reachable).then_some(now_ms))?,
            }
        }
        Ok(())
    }

    /// Every instance: its helper, its tab, and since when nothing can bring
    /// the tab back.
    fn instances(&self) -> Result<Vec<(String, String, Option<i64>)>, Refusal> {
        self.with(|connection| {
            let mut statement = connection
                .prepare("SELECT helper, instance, orphaned_ms FROM scopes WHERE instance != ''")
                .map_err(Refusal::failed)?;
            statement
                .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))
                .and_then(Iterator::collect)
                .map_err(Refusal::failed)
        })
    }

    fn mark(&self, helper: &str, tab: &str, orphaned_ms: Option<i64>) -> Result<(), Refusal> {
        self.with(|connection| {
            connection
                .execute(
                    "UPDATE scopes SET orphaned_ms = ?3 WHERE helper = ?1 AND instance = ?2",
                    params![helper, tab, orphaned_ms],
                )
                .map(drop)
                .map_err(Refusal::failed)
        })
    }

    fn end(&self, helper: &str, tab: &str) -> Result<(), Refusal> {
        if let Some(folder) = self.folder(helper, tab) {
            self.discard(&folder)?;
        }
        self.with(|connection| {
            let transaction = connection.transaction().map_err(Refusal::failed)?;
            for table in ["entries", "scopes"] {
                transaction
                    .execute(
                        &format!("DELETE FROM {table} WHERE helper = ?1 AND instance = ?2"),
                        params![helper, tab],
                    )
                    .map_err(Refusal::failed)?;
            }
            transaction.commit().map_err(Refusal::failed)?;
            scrub(connection);
            Ok(())
        })
    }

    fn folder(&self, helper: &str, instance: &str) -> Option<PathBuf> {
        let name = if instance == SHARED { SHARED_FOLDER } else { instance };
        self.root.as_ref().map(|root| root.join(FOLDERS).join(helper).join(name))
    }

    /// A tab's folder with no row (a power cut lost the newest rows, or the
    /// file of values is gone) is a scope again, so it is kept as long as any
    /// other. Only names this module makes are read.
    fn adopt_folders(&self, now_ms: i64) -> Result<(), Refusal> {
        let Some(root) = &self.root else { return Ok(()) };
        for helper in folder_names(&root.join(FOLDERS), is_helper_key) {
            for tab in folder_names(&root.join(FOLDERS).join(&helper), is_tab_id) {
                self.with(|connection| {
                    connection
                        .execute(
                            "INSERT OR IGNORE INTO scopes(helper, instance, created_ms)
                             VALUES(?1, ?2, ?3)",
                            params![helper, tab, now_ms],
                        )
                        .map(drop)
                        .map_err(Refusal::failed)
                })?;
            }
        }
        Ok(())
    }

    /// Takes `folder` away now; its bytes go on [`Self::empty_trash`]'s
    /// thread.
    fn discard(&self, folder: &Path) -> Result<(), Refusal> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let Some(root) = &self.root else { return Ok(()) };
        if !folder.exists() {
            return Ok(());
        }
        let trash = root.join(FOLDERS).join(TRASH);
        make_private_folder(&trash).map_err(Refusal::failed)?;
        // Free also after a restart whose thread has not emptied it yet.
        let place = loop {
            let name = format!("{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed));
            let place = trash.join(name);
            if !place.exists() {
                break place;
            }
        };
        std::fs::rename(folder, place).map_err(Refusal::failed)?;
        self.empty_trash();
        Ok(())
    }

    /// Deletes what is in the trash, off this thread. What it cannot delete
    /// (a helper wrote there meanwhile) waits for the next time.
    fn empty_trash(&self) {
        let Some(root) = &self.root else { return };
        let trash = root.join(FOLDERS).join(TRASH);
        if !trash.exists() {
            return;
        }
        // thread-owner: ends once the folders it found are deleted; the
        // daemon may end first, and the next one goes on.
        let spawned = std::thread::Builder::new()
            .name("helper-storage-trash".into())
            .spawn(move || remove_folders_in(&trash));
        if let Err(error) = spawned {
            eprintln!("cmux: deleted helper data waits for the next start: {error}");
        }
    }
}

fn open_database(root: Option<&Path>) -> Result<Connection, Refusal> {
    let Some(root) = root else {
        let mut connection = Connection::open_in_memory().map_err(Refusal::failed)?;
        prepare(&mut connection)?;
        return Ok(connection);
    };
    let path = root.join(DATABASE);
    match read_format(&path) {
        Err(error) if is_damaged(&error) => set_aside(root)?,
        other => check_format(other.map_err(Refusal::failed)?)?,
    }
    let mut connection = Connection::open(&path).map_err(Refusal::failed)?;
    prepare(&mut connection)?;
    Ok(connection)
}

/// The format of the file at `path`, 0 for a new one. Reads the schema too, so
/// a file that is no database, or whose first page is torn, says so here.
fn read_format(path: &Path) -> rusqlite::Result<u32> {
    let connection = Connection::open(path)?;
    connection.query_row("SELECT COUNT(*) FROM sqlite_master", [], |_| Ok(()))?;
    connection.query_row("PRAGMA user_version", [], |row| row.get(0))
}

fn check_format(format: u32) -> Result<(), Refusal> {
    if format > FORMAT_VERSION {
        return Err(Refusal::new(
            "storage_newer",
            "this storage is in a newer format than this cmux reads; it was left as it is",
        ));
    }
    Ok(())
}

fn is_damaged(error: &rusqlite::Error) -> bool {
    use rusqlite::ErrorCode::{DatabaseCorrupt, NotADatabase};
    matches!(error.sqlite_error_code(), Some(DatabaseCorrupt | NotADatabase))
}

/// Renames the damaged file, and the log beside it, out of the way.
fn set_aside(root: &Path) -> Result<(), Refusal> {
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |time| time.as_millis());
    let kept = format!("{DATABASE}.damaged-{now}");
    for suffix in ["-wal", "-shm", ""] {
        let from = root.join(format!("{DATABASE}{suffix}"));
        if from.exists() {
            std::fs::rename(from, root.join(format!("{kept}{suffix}"))).map_err(Refusal::failed)?;
        }
    }
    eprintln!("cmux: helper storage could not be read; it was kept as {kept} and a new one begins");
    Ok(())
}

/// Sets `connection` up and brings its file to [`FORMAT_VERSION`].
fn prepare(connection: &mut Connection) -> Result<(), Refusal> {
    connection.pragma_update(None, "journal_mode", "WAL").ok();
    // Atomic across a crash of cmux or a helper; a power cut can lose the
    // newest writes, never tear one.
    connection.pragma_update(None, "synchronous", "NORMAL").map_err(Refusal::failed)?;
    connection.pragma_update(None, "secure_delete", "ON").map_err(Refusal::failed)?;
    let transaction = connection.transaction().map_err(Refusal::failed)?;
    transaction
        .execute_batch(
            "CREATE TABLE IF NOT EXISTS scopes (
               helper TEXT NOT NULL, instance TEXT NOT NULL, created_ms INTEGER NOT NULL,
               orphaned_ms INTEGER, PRIMARY KEY(helper, instance));
             CREATE TABLE IF NOT EXISTS entries (
               helper TEXT NOT NULL, instance TEXT NOT NULL, key TEXT NOT NULL,
               value TEXT NOT NULL, PRIMARY KEY(helper, instance, key));",
        )
        .map_err(Refusal::failed)?;
    transaction.pragma_update(None, "user_version", FORMAT_VERSION).map_err(Refusal::failed)?;
    transaction.commit().map_err(Refusal::failed)
}

fn read_values(
    connection: &Connection,
    helper: &str,
    instance: &str,
) -> Result<Map<String, Value>, Refusal> {
    let mut statement = connection
        .prepare("SELECT key, value FROM entries WHERE helper = ?1 AND instance = ?2")
        .map_err(Refusal::failed)?;
    let rows = statement
        .query_map(params![helper, instance], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(Refusal::failed)?;
    let mut values = Map::new();
    for row in rows {
        let (key, value) = row.map_err(Refusal::failed)?;
        values.insert(key, serde_json::from_str(&value).map_err(Refusal::failed)?);
    }
    Ok(values)
}

fn scope_exists(
    transaction: &Transaction<'_>,
    helper: &str,
    instance: &str,
) -> Result<bool, Refusal> {
    transaction
        .query_row(
            "SELECT 1 FROM scopes WHERE helper = ?1 AND instance = ?2",
            params![helper, instance],
            |_| Ok(()),
        )
        .optional()
        .map(|row| row.is_some())
        .map_err(Refusal::failed)
}

/// One change as it is stored; None deletes.
fn encode(key: &str, value: &Value) -> Result<Option<String>, Refusal> {
    if key.is_empty() || key.len() > MAX_KEY_BYTES {
        return Err(Refusal::new("key_invalid", "a key is 1 to 256 bytes"));
    }
    if value.is_null() {
        return Ok(None);
    }
    let text = serde_json::to_string(value).map_err(Refusal::failed)?;
    if text.len() > MAX_VALUE_BYTES {
        return Err(Refusal::new(
            "value_too_large",
            format!("the value of {key} is larger than 64 KiB; keep it in the storage folder"),
        ));
    }
    Ok(Some(text))
}

/// Stores or deletes one key; whether stored bytes went away.
fn apply(
    transaction: &Transaction<'_>,
    helper: &str,
    instance: &str,
    key: &str,
    value: Option<&str>,
) -> Result<bool, Refusal> {
    match value {
        Some(value) => transaction
            .execute(
                "INSERT INTO entries(helper, instance, key, value) VALUES(?1, ?2, ?3, ?4)
                 ON CONFLICT(helper, instance, key) DO UPDATE SET value = excluded.value",
                params![helper, instance, key, value],
            )
            .map(|_| false),
        None => transaction
            .execute(
                "DELETE FROM entries WHERE helper = ?1 AND instance = ?2 AND key = ?3",
                params![helper, instance, key],
            )
            .map(|rows| rows > 0),
    }
    .map_err(Refusal::failed)
}

/// Leaves no deleted bytes in the write-ahead log. Best effort: the next
/// delete does it again.
fn scrub(connection: &Connection) {
    let _ = crate::workspace_registry::truncate_wal_after_delete(
        connection,
        std::time::Duration::from_secs(5),
    );
}

fn make_private_folder(folder: &Path) -> std::io::Result<()> {
    let mut builder = std::fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
    builder.create(folder)
}

fn remove_folders_in(trash: &Path) {
    for name in folder_names(trash, |_| true) {
        let _ = std::fs::remove_dir_all(trash.join(name));
    }
}

fn folder_names(folder: &Path, takes: impl Fn(&str) -> bool) -> Vec<String> {
    let Ok(entries) = std::fs::read_dir(folder) else { return Vec::new() };
    entries
        .filter_map(Result::ok)
        .filter_map(|entry| entry.file_name().into_string().ok())
        .filter(|name| takes(name))
        .collect()
}

#[cfg(test)]
#[path = "helper_storage_tests.rs"]
mod tests;
