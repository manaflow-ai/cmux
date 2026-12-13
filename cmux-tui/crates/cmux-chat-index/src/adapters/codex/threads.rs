//! The `threads` table of a Codex state database, read again only where it changed.
//!
//! Every running Codex writes the database about once a second, and each write is a store change
//! for the index (`ChatIndex::paths_changed`). A thread row holds its first prompt three times
//! (`title`, `preview`, `first_user_message`), so one read of the whole table reads every prompt:
//! 392 MB and ~100 ms for 3,285 threads on a lane VM (2026-10-31), about every 2 s, while about
//! two rows had changed.
//!
//! So each read first takes every row's key ([`Query::keys`]): its times, the value of every
//! small column the query reads or filters on, and only the byte length of the three prompt
//! columns, which SQLite answers from the row's header without reading the text (Codex's database
//! has `auto_vacuum` on, so its pointer map also lets SQLite pass the prompts' overflow pages to
//! the small columns stored after them: 25 MB on that database). Rows whose key
//! changed, or whose spawn edge came or went, are read again with the same SQL filters as a whole
//! read. A rewrite of a prompt column to the same length with no time bump is the one change a key
//! misses; the whole table is read again at least every [`FULL_AFTER`], so it shows by then.
//!
//! Reading every row's key into Rust was still a few milliseconds per write for 3,000 threads, in
//! each acpmux daemon. So a write is read through the database's write-ahead log ([`super::wal`]):
//! the rowids on the table leaf pages of the frames committed since the last read hold every row an
//! insert or update touched (the rows sharing those pages come too), and only those rows' keys are
//! read. A removed row is on no page: the table's row count (SQLite's own, from its b-tree) must be
//! the last read's plus the new rows, else every key is read. A WAL that SQLite restarted or
//! removed, or a table without rowids, reads every key too.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

use rusqlite::types::Value;
use rusqlite::{Connection, Row};

use super::wal;
use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::sqlite::{columns, open_read_only};
use crate::text::title_line;

/// The longest a same-length prompt rewrite without a time bump goes unseen while Codex writes.
const FULL_AFTER: Duration = Duration::from_secs(300);

/// Columns whose value is part of a row's key: every small one the query reads or filters on.
const KEYED_VALUES: &[&str] = &[
    "name",
    "cwd",
    "originator",
    "rollout_path",
    "archived",
    "has_user_event",
    "thread_source",
    "agent_nickname",
    "agent_role",
];

/// Columns whose byte length is part of a row's key: the prompts, too long to read every time.
const KEYED_LENGTHS: &[&str] = &["title", "preview", "first_user_message"];

/// Ids per `WHERE id IN (...)` read, under SQLite's variable limit.
const IDS_PER_READ: usize = 500;

/// Codex homes whose last read is kept; past it every one is read whole again.
const MAX_HOMES: usize = 16;

/// A row's key: its times, then the value or length of each keyed column.
type Key = Vec<Value>;

/// The last read of one Codex home's database.
struct Known {
    db: PathBuf,
    /// The database file's identity: a replaced file is read whole.
    file: (u64, u64),
    /// The tables' schema (`sqlite_master`, collations and defaults included): a change is read
    /// whole.
    schema: String,
    /// When the whole table was last read.
    full_at: Instant,
    /// How far the read saw the database's write-ahead log (None: no WAL then).
    wal: Option<wal::Mark>,
    /// Every row's id by rowid, ids that are not text included: `count(*)` is its length while no
    /// row went away.
    rowids: HashMap<i64, Value>,
    /// Every thread row by id, with the entry it gives (None: filtered out, or spawned).
    rows: HashMap<String, (Key, Option<ChatEntry>)>,
    /// The ids spawn edges named then.
    children: HashSet<String>,
}

static KNOWN: LazyLock<Mutex<HashMap<PathBuf, Known>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Forgets the last read of the Codex home `root`: its next read reads the whole table. For tests
/// that compare an incremental read with a whole one.
#[doc(hidden)]
pub fn forget(root: &Path) {
    if let Ok(mut known) = KNOWN.lock() {
        known.remove(root);
    }
}

/// The queries for one schema.
struct Query {
    /// Every column an entry needs.
    sql: String,
    /// The row filters: a person's thread, not a subagent's, and not one a spawn edge names.
    filters: String,
    /// Each row's key.
    keys: String,
    /// The child column of `thread_spawn_edges`, when the table has one.
    child: Option<&'static str>,
    /// Whether the table has rowids (a WITHOUT ROWID table is read whole each time).
    rowid: bool,
}

impl Query {
    fn new(conn: &Connection) -> rusqlite::Result<Self> {
        let cols = columns(conn, "threads")?;
        if !cols.contains("id") {
            return Err(rusqlite::Error::InvalidQuery);
        }
        let col =
            |name: &str| if cols.contains(name) { name.to_owned() } else { "NULL".to_owned() };
        let millis = |name: &str| {
            if cols.contains(&format!("{name}_ms")) {
                format!("{name}_ms")
            } else if cols.contains(name) {
                format!("{name} * 1000")
            } else {
                "NULL".to_owned()
            }
        };
        let mut filters = vec!["1 = 1".to_owned()];
        // `has_user_event` is only a hint: Codex 0.159+ leaves it 0 on every
        // thread. A thread is a chat when it has the flag or any user text.
        let texts: Vec<String> = ["first_user_message", "title", "preview", "name"]
            .into_iter()
            .filter(|name| cols.contains(*name))
            .map(|name| format!("coalesce({name}, '') <> ''"))
            .collect();
        if cols.contains("has_user_event") {
            let mut any = vec!["has_user_event = 1".to_owned()];
            any.extend(texts);
            filters.push(format!("({})", any.join(" OR ")));
        }
        if cols.contains("thread_source") {
            filters.push("coalesce(thread_source, '') <> 'subagent'".to_owned());
        }
        for agent_col in ["agent_nickname", "agent_role"] {
            if cols.contains(agent_col) {
                filters.push(format!("({agent_col} IS NULL OR {agent_col} = '')"));
            }
        }
        let child = spawn_child_column(conn);
        if let Some(child) = child {
            filters.push(format!(
                "id NOT IN (SELECT {child} FROM thread_spawn_edges WHERE {child} IS NOT NULL)"
            ));
        }
        let sql = format!(
            "SELECT id, {name}, {title}, {preview}, {first}, {cwd}, {created}, {updated}, {archived}, {originator}, {rollout}
             FROM threads",
            name = col("name"),
            title = col("title"),
            preview = col("preview"),
            first = col("first_user_message"),
            cwd = col("cwd"),
            created = millis("created_at"),
            updated = millis("updated_at"),
            archived = col("archived"),
            originator = col("originator"),
            rollout = col("rollout_path"),
        );
        let keyed: Vec<String> = [millis("created_at"), millis("updated_at")]
            .into_iter()
            .chain(KEYED_VALUES.iter().map(|name| col(name)))
            .chain(KEYED_LENGTHS.iter().map(|name| format!("octet_length({})", col(name))))
            .collect();
        let rowid = conn.prepare("SELECT rowid FROM threads LIMIT 0").is_ok();
        let keys = if rowid {
            format!("SELECT rowid, id, {} FROM threads", keyed.join(", "))
        } else {
            format!("SELECT NULL, id, {} FROM threads", keyed.join(", "))
        };
        Ok(Self { sql, filters: filters.join(" AND "), keys, child, rowid })
    }

    /// Every row's key, and every row's id by rowid. A row whose id is not text is never a chat a
    /// read can return.
    fn keys(
        &self,
        conn: &Connection,
    ) -> rusqlite::Result<(HashMap<String, Key>, HashMap<i64, Value>)> {
        let mut found = (HashMap::new(), HashMap::new());
        Self::keys_of(conn, &self.keys, [], &mut found)?;
        Ok(found)
    }

    /// The keys and ids of the rows at `rowids` (the ones a WAL page names; any that are not this
    /// table's rows match nothing, or a row read for nothing).
    fn keys_at(
        &self,
        conn: &Connection,
        rowids: &HashSet<i64>,
    ) -> rusqlite::Result<(HashMap<String, Key>, HashMap<i64, Value>)> {
        let mut found = (HashMap::new(), HashMap::new());
        let rowids: Vec<i64> = rowids.iter().copied().collect();
        for chunk in rowids.chunks(IDS_PER_READ) {
            let marks = vec!["?"; chunk.len()].join(", ");
            let sql = format!("{} WHERE rowid IN ({marks})", self.keys);
            Self::keys_of(conn, &sql, rusqlite::params_from_iter(chunk), &mut found)?;
        }
        Ok(found)
    }

    fn keys_of(
        conn: &Connection,
        sql: &str,
        params: impl rusqlite::Params,
        (keys, rowids): &mut (HashMap<String, Key>, HashMap<i64, Value>),
    ) -> rusqlite::Result<()> {
        let mut stmt = conn.prepare(sql)?;
        let width = stmt.column_count();
        let mut rows = stmt.query(params)?;
        while let Some(row) = rows.next()? {
            let id: Value = row.get(1)?;
            if let Some(rowid) = row.get::<_, Option<i64>>(0)? {
                rowids.insert(rowid, id.clone());
            }
            let Value::Text(id) = id else { continue };
            let key = (2..width).map(|at| row.get(at)).collect::<rusqlite::Result<Key>>()?;
            keys.insert(id, key);
        }
        Ok(())
    }

    /// The threads a spawn edge names (the filters leave those out), matched by SQLite's own
    /// `IN`, with the column affinity the filter's `NOT IN` uses.
    fn children(&self, conn: &Connection) -> rusqlite::Result<HashSet<String>> {
        let Some(child) = self.child else { return Ok(HashSet::new()) };
        let sql = format!(
            "SELECT id FROM threads
             WHERE id IN (SELECT {child} FROM thread_spawn_edges WHERE {child} IS NOT NULL)"
        );
        let mut stmt = conn.prepare(&sql)?;
        let ids = stmt.query_map([], |row| row.get::<_, Value>(0))?;
        let mut children = HashSet::new();
        for id in ids {
            if let Value::Text(id) = id? {
                children.insert(id);
            }
        }
        Ok(children)
    }

    /// The tables' schema as SQLite keeps it: the text of every table and index on them, the
    /// names matched without case as SQLite resolves them.
    fn schema(conn: &Connection) -> rusqlite::Result<String> {
        let mut stmt = conn.prepare(
            "SELECT group_concat(coalesce(sql, ''), char(10)) FROM (SELECT sql FROM sqlite_master
             WHERE lower(tbl_name) IN ('threads', 'thread_spawn_edges') ORDER BY type, name)",
        )?;
        stmt.query_row([], |row| row.get::<_, Option<String>>(0)).map(Option::unwrap_or_default)
    }
}

fn spawn_child_column(conn: &Connection) -> Option<&'static str> {
    let cols = columns(conn, "thread_spawn_edges").ok()?;
    ["child_thread_id", "child_id"].into_iter().find(|name| cols.contains(*name))
}

/// The chats of the `threads` table of `db`.
pub(super) fn query_threads(db: &Path) -> rusqlite::Result<Vec<ChatEntry>> {
    let root = db.parent().unwrap_or(db).to_path_buf();
    let real_root = fs::canonicalize(&root).unwrap_or_else(|_| root.clone());
    let file = file_id(db).ok_or(rusqlite::Error::InvalidQuery)?;
    // Taken out for this read: a read that fails leaves none, and the next one reads whole.
    let mut known = KNOWN.lock().ok().and_then(|mut known| known.remove(&root));
    // The WAL first: the snapshot below sees at least every frame read here, so a frame committed
    // between the two is read again next time, never missed.
    let (changed, wal) = wal::changed_since(db, known.as_mut().and_then(|known| known.wal.take()));
    let conn = open_read_only(db)?;
    // One snapshot for the schema, the queries built from it, the keys and the rows: a write
    // between them is read on its own burst.
    let snapshot = conn.unchecked_transaction()?;
    let schema = Query::schema(&conn)?;
    let query = Query::new(&conn)?;
    let children = query.children(&conn)?;
    let known = known.filter(|known| {
        known.db == db
            && known.file == file
            && known.schema == schema
            && known.full_at.elapsed() < FULL_AFTER
    });
    // The rows a WAL page names, when they are the whole change: no row went away (the count is
    // the last read's plus the new rowids) and no rowid now holds another id.
    let paged = match (&known, changed) {
        (Some(known), Some(changed)) if query.rowid => {
            let (keys, found) = query.keys_at(&conn, &changed)?;
            let moved = found
                .iter()
                .any(|(rowid, id)| known.rowids.get(rowid).is_some_and(|held| held != id));
            let added = found.keys().filter(|rowid| !known.rowids.contains_key(rowid)).count();
            let total: i64 =
                conn.query_row("SELECT count(*) FROM threads", [], |row| row.get(0))?;
            (!moved && total == (known.rowids.len() + added) as i64).then_some((keys, found))
        }
        _ => None,
    };
    let mut full_at = known.as_ref().map(|known| known.full_at);
    let (mut rows, spawned, mut rowids) =
        known.map(|known| (known.rows, known.children, known.rowids)).unwrap_or_default();
    // The keys of the rows to compare: the paged ones, or every row.
    let keys = match paged {
        Some((keys, found)) => {
            rowids.extend(found);
            keys
        }
        None => {
            let (keys, found) = query.keys(&conn)?;
            // A row is read again when its key changed; one the keys do not name is gone.
            rows.retain(|id, (key, _)| keys.get(id) == Some(key));
            rowids = found;
            keys
        }
    };
    let whole = rows.is_empty();
    // A row is read again when its key changed, or a spawn edge naming it came or went.
    let mut unread: Vec<(String, Key)> = keys
        .iter()
        .filter(|(id, key)| rows.get(*id).is_none_or(|(held, _)| held != *key))
        .map(|(id, key)| (id.clone(), key.clone()))
        .collect();
    let listed: HashSet<String> = unread.iter().map(|(id, _)| id.clone()).collect();
    for id in children.symmetric_difference(&spawned) {
        if listed.contains(id) {
            continue;
        }
        let key = keys.get(id).or_else(|| rows.get(id).map(|(key, _)| key));
        if let Some(key) = key {
            unread.push((id.clone(), key.clone()));
        }
    }
    // Every unread row is filtered out unless the filtered read returns it.
    for (id, key) in &unread {
        rows.insert(id.clone(), (key.clone(), None));
    }
    let unread_keys: HashMap<String, Key> = unread.iter().cloned().collect();
    let read_row = |row: &Row<'_>| entry(row, db, &root, &real_root);
    if whole {
        full_at = Some(Instant::now());
        let mut stmt = conn.prepare(&format!("{} WHERE {}", query.sql, query.filters))?;
        let read = stmt.query_map([], &read_row)?;
        keep(&mut rows, &unread_keys, read)?;
    } else {
        for ids in unread.chunks(IDS_PER_READ) {
            let marks = vec!["?"; ids.len()].join(", ");
            let sql = format!("{} WHERE id IN ({marks}) AND {}", query.sql, query.filters);
            let mut stmt = conn.prepare(&sql)?;
            let ids = ids.iter().map(|(id, _)| id);
            let read = stmt.query_map(rusqlite::params_from_iter(ids), &read_row)?;
            keep(&mut rows, &unread_keys, read)?;
        }
    }
    drop(snapshot);
    let mut entries: Vec<ChatEntry> =
        rows.values().filter_map(|(_, entry)| entry.clone()).collect();
    entries.sort_by(|a, b| a.session_id.cmp(&b.session_id));
    if let Ok(mut known) = KNOWN.lock() {
        if known.len() >= MAX_HOMES {
            known.clear();
        }
        let full_at = full_at.unwrap_or_else(Instant::now);
        let db = db.to_path_buf();
        known.insert(root, Known { db, file, schema, full_at, wal, rowids, rows, children });
    }
    Ok(entries)
}

/// Keeps each read row's entry under its key; a row the keys did not see (none can, in one
/// snapshot) is left for the next read.
fn keep(
    rows: &mut HashMap<String, (Key, Option<ChatEntry>)>,
    keys: &HashMap<String, Key>,
    read: impl Iterator<Item = rusqlite::Result<ChatEntry>>,
) -> rusqlite::Result<()> {
    for entry in read {
        let entry = entry?;
        if let Some(key) = keys.get(&entry.session_id) {
            rows.insert(entry.session_id.clone(), (key.clone(), Some(entry)));
        }
    }
    Ok(())
}

/// One row of [`Query::sql`] the filters passed.
fn entry(row: &Row<'_>, db: &Path, root: &Path, real_root: &Path) -> rusqlite::Result<ChatEntry> {
    let text = |index: usize| row.get::<_, Option<String>>(index);
    let candidates = [
        (text(1)?, TitleSource::Custom),
        (text(2)?, TitleSource::Ai),
        (text(3)?, TitleSource::Prompt),
        (text(4)?, TitleSource::Prompt),
    ];
    let (title, title_source) = candidates
        .into_iter()
        .find_map(|(value, source)| {
            value.as_deref().and_then(title_line).map(|title| (Some(title), Some(source)))
        })
        .unwrap_or((None, None));
    let created_ms = row.get::<_, Option<i64>>(6)?;
    Ok(ChatEntry {
        harness: AdapterKind::Codex,
        session_id: row.get(0)?,
        title,
        title_source,
        cwd: text(5)?.filter(|cwd| !cwd.is_empty()),
        created_ms,
        updated_ms: row.get::<_, Option<i64>>(7)?.or(created_ms).unwrap_or(0),
        message_count: None,
        // A recorded path outside the home is not followed (it could be
        // anywhere, guarded folders included).
        source_path: text(10)?
            .map(PathBuf::from)
            .filter(|path| {
                path.is_absolute() && (path.starts_with(root) || path.starts_with(real_root))
            })
            .unwrap_or_else(|| db.to_path_buf()),
        originator: text(9)?,
        archived: row.get::<_, Option<i64>>(8)?.unwrap_or(0) != 0,
        resume: Resume::Adopt,
    })
}

/// The file at `path`: its device and inode on Unix, its creation time elsewhere.
fn file_id(path: &Path) -> Option<(u64, u64)> {
    let meta = fs::metadata(path).ok()?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Some((meta.dev(), meta.ino()))
    }
    #[cfg(not(unix))]
    {
        let created = meta.created().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?;
        Some((created.as_secs(), u64::from(created.subsec_nanos())))
    }
}

#[cfg(test)]
#[path = "threads_tests.rs"]
mod tests;
