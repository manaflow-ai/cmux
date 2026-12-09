//! The list of every window record (`window_record.list` with no part, and
//! `window_records` of the session snapshot every client starts from).
//!
//! One row that cannot be read does not fail the list. A row whose stored
//! content cannot be read (its record is not JSON, a column holds another
//! type than the daemon writes, a number does not fit) is left out, counted
//! and named once in the daemon's log, with the count; the other records
//! answer. Before, one such row failed the list for every window,
//! and with it the session snapshot.
//!
//! The daemon writes no such row: it stores the JSON it serialized itself,
//! in columns of the types it reads. One comes from outside it: a registry
//! file damaged or repaired by hand or by a tool, another program writing
//! the table, or a later build that stores a column another way and is
//! swapped back to this one.
//!
//! A read the registry itself fails (I/O, a locked or malformed database, a
//! missing table) still fails the list ([`is_of_the_row`]): an answer
//! without a record means that record cannot be read, never that the read
//! was cut short. A request for the unreadable record itself (a page of it,
//! a put or a patch over it) is still refused; only the list leaves it out.

use std::collections::BTreeSet;
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

use rusqlite::Connection;
use serde_json::Value;

use super::window_record_store::{COLUMNS, listed, record_id, row, validate_key};

/// Rows the list left out since this process started.
static UNREADABLE: AtomicU64 = AtomicU64::new(0);
/// The record ids the log named already: a row that stays is named once.
static NAMED: Mutex<BTreeSet<String>> = Mutex::new(BTreeSet::new());
/// The most ids the log names; past it a row is still counted.
const MAX_NAMED: usize = 64;

/// How many times the list left a row out since this process started. The
/// log line of a row carries the same count; no request answers it yet.
#[cfg(test)]
pub(crate) fn unreadable_records() -> u64 {
    UNREADABLE.load(Ordering::Relaxed)
}

/// A row the list left out: its record id as far as it can be read, and why.
pub(crate) struct LeftOut {
    pub(crate) id: String,
    pub(crate) error: anyhow::Error,
}

/// Every record of every install, ordered by install then window, without
/// the rows that cannot be read (see the module).
pub(crate) fn record_snapshots(connection: &Connection) -> anyhow::Result<Vec<Value>> {
    let (snapshots, left_out) = read(connection)?;
    for left in &left_out {
        let count = UNREADABLE.fetch_add(1, Ordering::Relaxed).saturating_add(1);
        let first = NAMED
            .lock()
            .map(|mut named| named.len() < MAX_NAMED && named.insert(left.id.clone()))
            .unwrap_or(false);
        if first {
            eprintln!(
                "cmux-tui: window record {} cannot be read and is left out of the list of \
                 records ({count} left out since this daemon started; a record is named \
                 once): {:#}",
                left.id, left.error
            );
        }
    }
    Ok(snapshots)
}

/// The list and the rows it leaves out, in the table's order.
pub(crate) fn read(connection: &Connection) -> anyhow::Result<(Vec<Value>, Vec<LeftOut>)> {
    let mut statement = connection
        .prepare(&format!("SELECT {COLUMNS} FROM window_records ORDER BY install_id, window_id"))?;
    // Every row first, as before: a record in parts is read by other statements.
    let found = {
        let mut found = Vec::new();
        let mut rows = statement.query([])?;
        while let Some(next) = rows.next()? {
            found.push(row(next).map_err(|error| (label(next), anyhow::Error::from(error))));
        }
        found
    };
    let (mut snapshots, mut left_out) = (Vec::new(), Vec::new());
    for fields in found {
        let answer = fields.and_then(|fields| {
            let id = record_id(&fields.0, &fields.1);
            listed(connection, fields).map_err(|error| (id, error))
        });
        match answer {
            Ok(snapshot) => snapshots.push(snapshot),
            Err((id, error)) if is_of_the_row(&error) => left_out.push(LeftOut { id, error }),
            Err((_, error)) => return Err(error),
        }
    }
    Ok((snapshots, left_out))
}

/// Whether `error` is about what one row holds (text that is not JSON, a
/// column of another type, a number that does not fit) and not about the
/// registry: every SQLite error but the conversion of a stored value is the
/// registry's.
pub(crate) fn is_of_the_row(error: &anyhow::Error) -> bool {
    use rusqlite::Error as Sql;
    error.chain().all(|cause| match cause.downcast_ref::<Sql>() {
        None => true,
        Some(
            Sql::InvalidColumnType(..)
            | Sql::FromSqlConversionFailure(..)
            | Sql::IntegralValueOutOfRange(..)
            | Sql::Utf8Error(..),
        ) => true,
        Some(_) => false,
    })
}

/// The record id of a row for the log. A row that cannot be read may hold
/// anything in its key columns, so a key is written only when it is one.
fn label(found: &rusqlite::Row<'_>) -> String {
    let key = |index: usize| {
        found
            .get_ref(index)
            .ok()
            .and_then(|value| value.as_str().ok().map(str::to_owned))
            .filter(|text| validate_key("key", text).is_ok())
            .unwrap_or_else(|| "?".to_owned())
    };
    record_id(&key(0), &key(1))
}
