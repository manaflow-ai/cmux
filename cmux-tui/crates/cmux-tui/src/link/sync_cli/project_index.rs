//! Local read index for a single manifest's entry numbers, in SQLite: on disk, with a few MB of
//! page cache, whatever the folder holds. [`Index::build`] makes it in a private temporary
//! database; the listing's child process ([`super::prepare`]) [`Index::save`]s it to a file, and
//! the serving process [`Index::open`]s that file read-only and unlinks it, so it needs no crash
//! cleanup either.

use std::ffi::OsString;
use std::os::unix::ffi::{OsStrExt as _, OsStringExt as _};
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use cmux_projection::link::Source;
use cmux_projection::wire::{self, Part};
use rusqlite::{Connection, OptionalExtension as _, params};

use super::super::local::{self, LocalFile, Source as Origin};
use super::{mtime_ns, open, read_range};

const FILE: u8 = 1;
const CHECKED: u8 = 2;
const MADE: u8 = 3;
const STABLE_TRIES: u32 = 3;

pub(super) struct Index {
    db: Mutex<Connection>,
    root: PathBuf,
    root_identity: Option<(u64, u64)>,
}

impl Index {
    pub(super) fn build(
        root: &Path,
        root_identity: Option<(u64, u64)>,
        rows: impl Iterator<Item = (u32, String, LocalFile, u64, i64)>,
    ) -> anyhow::Result<Self> {
        // An empty filename opens a private temporary database. Keep the page cache small
        // regardless of how many files the folder holds. There is no durable transaction to
        // recover: a helper can only publish the manifest after this build succeeds.
        let mut db = Connection::open("")?;
        db.execute_batch(
            "PRAGMA temp_store=FILE;
             PRAGMA cache_size=-2048;
             PRAGMA journal_mode=OFF;
             CREATE TABLE reads (
                 id INTEGER PRIMARY KEY, relative TEXT NOT NULL, kind INTEGER NOT NULL,
                 data BLOB NOT NULL, root BLOB, dev INTEGER, ino INTEGER,
                 root_dev INTEGER, root_ino INTEGER, size INTEGER NOT NULL, mtime INTEGER NOT NULL
             );",
        )?;
        let transaction = db.transaction()?;
        {
            let mut insert = transaction.prepare(
                "INSERT INTO reads VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
            )?;
            for (id, relative, file, size, mtime) in rows {
                let (kind, data, root, identity, root_identity) = match &file.source {
                    Origin::File(path) => (FILE, path.as_os_str().as_bytes(), None, file.id, None),
                    Origin::Checked(at) => (
                        CHECKED,
                        at.relative.as_bytes(),
                        Some(at.root.as_os_str().as_bytes()),
                        Some(at.identity),
                        Some(at.root_identity),
                    ),
                    Origin::Bytes(bytes) => (MADE, bytes.as_slice(), None, None, None),
                };
                insert.execute(params![
                    id,
                    relative,
                    kind,
                    data,
                    root,
                    identity.map(|id| id.0 as i64),
                    identity.map(|id| id.1 as i64),
                    root_identity.map(|id| id.0 as i64),
                    root_identity.map(|id| id.1 as i64),
                    i64::try_from(size)?,
                    mtime,
                ])?;
            }
        }
        transaction.commit()?;
        Ok(Self { db: Mutex::new(db), root: root.to_owned(), root_identity })
    }

    pub(super) fn root_identity(&self) -> Option<(u64, u64)> {
        self.root_identity
    }

    /// Writes the index to a new file at `path`, for [`Index::open`] in another process.
    pub(super) fn save(&self, path: &Path) -> anyhow::Result<()> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let target = path.to_str().ok_or_else(|| anyhow::anyhow!("a non-UTF-8 index path"))?;
        db.execute("VACUUM INTO ?1", params![target])?;
        Ok(())
    }

    /// The index [`Index::save`]d at `path`, read-only, for files below `root`. The caller may
    /// unlink `path` once this returns: the connection keeps its descriptor.
    pub(super) fn open(
        path: &Path,
        root: &Path,
        root_identity: Option<(u64, u64)>,
    ) -> anyhow::Result<Self> {
        use rusqlite::OpenFlags;
        let db = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )?;
        db.execute_batch("PRAGMA cache_size=-2048; PRAGMA mmap_size=0;")?;
        // Open the file now, while it still has a name: SQLite opens it lazily.
        db.query_row("SELECT count(*) FROM sqlite_master", [], |_| Ok(()))?;
        Ok(Self { db: Mutex::new(db), root: root.to_owned(), root_identity })
    }

    fn lookup(&self, index: u32, offset: u64, len: u32) -> rusqlite::Result<Option<Read>> {
        let db = self.db.lock().unwrap_or_else(PoisonError::into_inner);
        let mut select = db.prepare_cached(
            "SELECT relative, kind, size, mtime,
                    CASE WHEN kind = ?2 THEN substr(data, ?3, ?4) ELSE data END,
                    root, dev, ino, root_dev, root_ino
               FROM reads WHERE id = ?1",
        )?;
        // SQLite's substr starts at 1; an offset past its integer range is past EOF
        // for any BLOB. Select just the requested bytes of synthesized files.
        let start = i64::try_from(offset).unwrap_or(i64::MAX).saturating_add(1);
        select
            .query_row(params![index, MADE, start, len.min(wire::MAX_READ)], |row| {
                let identity = |first| -> rusqlite::Result<_> {
                    let dev: Option<i64> = row.get(first)?;
                    let ino: Option<i64> = row.get(first + 1)?;
                    Ok(dev.zip(ino).map(|(dev, ino)| (dev as u64, ino as u64)))
                };
                let missing_identity = || rusqlite::Error::InvalidQuery;
                let id = identity(6)?;
                let data: Vec<u8> = row.get(4)?;
                let source = match row.get::<_, u8>(1)? {
                    MADE => Origin::Bytes(data),
                    FILE => Origin::File(PathBuf::from(OsString::from_vec(data))),
                    CHECKED => Origin::Checked(local::Checked {
                        root: PathBuf::from(OsString::from_vec(row.get(5)?)),
                        relative: String::from_utf8(data).map_err(|error| {
                            rusqlite::Error::FromSqlConversionFailure(
                                4,
                                rusqlite::types::Type::Blob,
                                Box::new(error),
                            )
                        })?,
                        identity: id.ok_or_else(missing_identity)?,
                        root_identity: identity(8)?.ok_or_else(missing_identity)?,
                    }),
                    _ => return Err(rusqlite::Error::InvalidQuery),
                };
                Ok(Read {
                    relative: row.get(0)?,
                    size: row.get::<_, i64>(2)? as u64,
                    mtime: row.get(3)?,
                    file: LocalFile { source, permissions: 0, id },
                })
            })
            .optional()
    }

    fn relist(&self, read: &Read) -> Option<std::fs::File> {
        let (opened, _, root) =
            super::super::place::open_beneath(&self.root, &read.relative).ok()?;
        if self.root_identity.is_some_and(|listed| listed != root)
            || matches!(&read.file.source, Origin::Checked(at) if at.root_identity != root)
        {
            return None;
        }
        Some(opened)
    }

    fn read_index(&self, index: u32, offset: u64, len: u32, whole: bool) -> Part {
        let read = match self.lookup(index, offset, len) {
            Ok(Some(read)) => read,
            Ok(None) => return Part::status(wire::REFUSED),
            Err(_) => return Part::status(wire::FAILED),
        };
        if whole && read.size > u64::from(wire::MAX_READ) {
            return Part::status(wire::FAILED);
        }
        if let Origin::Bytes(bytes) = read.file.source {
            return Part::ok(bytes);
        }
        for _ in 0..STABLE_TRIES {
            // The catalog is the mount's original snapshot. An inode replaced at its
            // listed path can still be read by walking beneath the same root without links.
            let Some(opened) = open(&read.file).ok().or_else(|| self.relist(&read)) else {
                return Part::status(wire::FAILED);
            };
            let Ok(before) = opened.metadata() else { return Part::status(wire::FAILED) };
            let Some(bytes) = read_range(&opened, before.len(), offset, len.min(wire::MAX_READ))
            else {
                return Part::status(wire::FAILED);
            };
            let Ok(after) = opened.metadata() else { return Part::status(wire::FAILED) };
            if (after.len(), mtime_ns(&after)) != (before.len(), mtime_ns(&before)) {
                continue;
            }
            if (before.len(), mtime_ns(&before)) == (read.size, read.mtime) {
                return Part::ok(bytes);
            }
            // Always return the fresh stat when it differs from the snapshot. A machine
            // reconnecting after a lost response must see the same change.
            let stat = wire::Restat {
                size: before.len(),
                mtime_ns: mtime_ns(&before),
                mode: local::permissions_of(before.mode()),
            };
            let mut part = Part::restated(stat, &bytes);
            if whole && stat.size > u64::from(wire::MAX_READ) {
                part.keep_stat_only();
            }
            return part;
        }
        Part::status(wire::FAILED)
    }
}

struct Read {
    relative: String,
    size: u64,
    mtime: i64,
    file: LocalFile,
}

impl Source for Index {
    fn read(&self, entry: u32, offset: u64, len: u32) -> Part {
        self.read_index(entry, offset, len, false)
    }

    fn whole(&self, entry: u32) -> Part {
        self.read_index(entry, 0, wire::MAX_READ, true)
    }
}
