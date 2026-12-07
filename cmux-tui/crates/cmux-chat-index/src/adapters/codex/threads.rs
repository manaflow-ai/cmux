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
//! each acpmux daemon. Codex bumps `updated_at_ms` to the turn's time on each write, so the rows a
//! write bumped are read through Codex's index on that column (the rows at or past the newest time
//! read last). They are the whole change only when the table, summed inside SQLite as one digest of
//! every row's key ([`ROW_HASH`]), is what the last read plus those rows give: then nothing
//! else changed. Any other change (a rename, an archive or a removed row, alone or in the same
//! burst as a bumped write) leaves the digest off, and every row's key is read.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};

use rusqlite::types::{Value, ValueRef};
use rusqlite::{Connection, Row};

use crate::entry::{AdapterKind, ChatEntry, Resume, TitleSource};
use crate::sqlite::{columns, open_read_only};
use crate::text::title_line;

/// The longest a same-length prompt rewrite without a time bump goes unseen while Codex writes.
const FULL_AFTER: Duration = Duration::from_secs(300);

/// The SQL function that hashes one row's id and key ([`row_hash`]), summed by [`Query::digest`].
const ROW_HASH: &str = "cmux_row_hash";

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
    /// The sum of every row's [`row_hash`]: what [`Query::digest`] answers while no row changed.
    digest: i64,
    /// The newest `updated_at_ms` any row had then (None: no such column, or no row).
    newest: Option<i64>,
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
    /// The keys of the rows whose `updated_at_ms` is at least `?1`, read through Codex's index on
    /// it, when the table has the column.
    bumped: Option<String>,
    /// The row count and the sum of every row's [`ROW_HASH`] of its id and key.
    digest: String,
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
        let keys = format!("SELECT id, {} FROM threads", keyed.join(", "));
        let bumped =
            cols.contains("updated_at_ms").then(|| format!("{keys} WHERE updated_at_ms >= ?1"));
        let digest = format!(
            "SELECT count(*), coalesce(sum({ROW_HASH}(id, {})), 0) FROM threads WHERE typeof(id) = 'text'",
            keyed.join(", ")
        );
        Ok(Self { sql, filters: filters.join(" AND "), keys, child, bumped, digest })
    }

    /// Every row's key. A row whose id is not text is never a chat a read can return.
    fn keys(&self, conn: &Connection) -> rusqlite::Result<HashMap<String, Key>> {
        Self::keys_of(conn, &self.keys, [])
    }

    /// The keys of the rows bumped to `newest` or later; None when the table has no
    /// `updated_at_ms`.
    fn bumped(
        &self,
        conn: &Connection,
        newest: i64,
    ) -> rusqlite::Result<Option<HashMap<String, Key>>> {
        let Some(sql) = &self.bumped else { return Ok(None) };
        Self::keys_of(conn, sql, [newest]).map(Some)
    }

    fn keys_of(
        conn: &Connection,
        sql: &str,
        params: impl rusqlite::Params,
    ) -> rusqlite::Result<HashMap<String, Key>> {
        let mut stmt = conn.prepare(sql)?;
        let width = stmt.column_count();
        let mut rows = stmt.query(params)?;
        let mut keys = HashMap::new();
        while let Some(row) = rows.next()? {
            let Value::Text(id) = row.get(0)? else { continue };
            let key = (1..width).map(|at| row.get(at)).collect::<rusqlite::Result<Key>>()?;
            keys.insert(id, key);
        }
        Ok(keys)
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
    let known = KNOWN.lock().ok().and_then(|mut known| known.remove(&root));
    let conn = open_read_only(db)?;
    add_row_hash(&conn)?;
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
    // Codex bumps a thread's `updated_at_ms` on each turn: the rows bumped since the last read,
    // read through its index on the column, are the whole change when the table's digest is the
    // last read's with those rows in it. Else (a rename, an archive, a removed row, alone or beside
    // a bumped write) every row's key is read into Rust. The digest is one SQLite pass over the
    // keyed columns, no allocation: exact, but its cost grows with the table (2026-12-06: 5.4 ms
    // for 3,000 bench threads, about 46 ms for a 26,837-thread `state_5.sqlite` whose rows carry
    // their late columns in overflow pages).
    let bumped = match &known {
        Some(Known { newest: Some(newest), rows, digest, .. }) => {
            match query.bumped(&conn, *newest)? {
                Some(bumped) => {
                    // What the table sums to when the bumped rows are the whole change.
                    let mut expected = (rows.len() as i64, *digest);
                    for (id, key) in &bumped {
                        if let Some((held, _)) = rows.get(id) {
                            expected.0 -= 1;
                            expected.1 = expected.1.wrapping_sub(row_hash_of(id, held));
                        }
                        expected.0 += 1;
                        expected.1 = expected.1.wrapping_add(row_hash_of(id, key));
                    }
                    let found: (i64, i64) =
                        conn.query_row(&query.digest, [], |row| Ok((row.get(0)?, row.get(1)?)))?;
                    (found == expected).then_some(bumped)
                }
                None => None,
            }
        }
        _ => None,
    };
    let mut full_at = known.as_ref().map(|known| known.full_at);
    let mut newest = known.as_ref().and_then(|known| known.newest);
    let (mut rows, spawned) = known.map(|known| (known.rows, known.children)).unwrap_or_default();
    // The keys of the rows to compare: the bumped ones, or every row.
    let keys = match bumped {
        Some(bumped) => bumped,
        None => {
            let keys = query.keys(&conn)?;
            // A row is read again when its key changed; one the keys do not name is gone.
            rows.retain(|id, (key, _)| keys.get(id) == Some(key));
            newest = None;
            keys
        }
    };
    newest = keys.values().filter_map(updated_ms).chain(newest).max();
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
        let digest =
            rows.iter().fold(0i64, |sum, (id, (key, _))| sum.wrapping_add(row_hash_of(id, key)));
        let db = db.to_path_buf();
        known.insert(root, Known { db, file, schema, full_at, newest, digest, rows, children });
    }
    Ok(entries)
}

/// One row's hash of its id and key: FNV-1a over each value's type and bytes, cut to 31 bits so
/// SQLite's integer `sum` over any table that fits in memory cannot overflow. [`ROW_HASH`] hashes
/// the same values on SQLite's side.
fn row_hash<'a>(values: impl Iterator<Item = ValueRef<'a>>) -> i64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    let mut eat = |bytes: &[u8]| {
        for byte in bytes {
            hash ^= u64::from(*byte);
            hash = hash.wrapping_mul(0x0100_0000_01b3);
        }
    };
    for value in values {
        match value {
            ValueRef::Null => eat(&[0]),
            ValueRef::Integer(n) => {
                eat(&[1]);
                eat(&n.to_le_bytes());
            }
            ValueRef::Real(x) => {
                eat(&[2]);
                eat(&x.to_bits().to_le_bytes());
            }
            ValueRef::Text(bytes) | ValueRef::Blob(bytes) => {
                eat(&[if matches!(value, ValueRef::Text(_)) { 3 } else { 4 }]);
                eat(&(bytes.len() as u64).to_le_bytes());
                eat(bytes);
            }
        }
    }
    (hash & 0x7fff_ffff) as i64
}

fn row_hash_of(id: &str, key: &Key) -> i64 {
    row_hash(std::iter::once(ValueRef::Text(id.as_bytes())).chain(key.iter().map(ValueRef::from)))
}

/// Registers [`ROW_HASH`] on `conn`.
fn add_row_hash(conn: &Connection) -> rusqlite::Result<()> {
    use rusqlite::functions::FunctionFlags;
    conn.create_scalar_function(
        ROW_HASH,
        -1,
        FunctionFlags::SQLITE_UTF8 | FunctionFlags::SQLITE_DETERMINISTIC,
        |ctx| Ok(row_hash((0..ctx.len()).map(|at| ctx.get_raw(at)))),
    )
}

/// A key's `updated_at` time in milliseconds (its second value).
fn updated_ms(key: &Key) -> Option<i64> {
    match key.get(1) {
        Some(Value::Integer(ms)) => Some(*ms),
        _ => None,
    }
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
