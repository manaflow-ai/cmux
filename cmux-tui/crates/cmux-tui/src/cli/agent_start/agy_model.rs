//! The model an Antigravity (`agy`) conversation last ran, so a resume
//! starts it on that model and effort again.
//!
//! `agy --conversation <id>` does not restore a conversation's model: the
//! CLI starts on its global default (`model` in
//! `~/.gemini/antigravity-cli/settings.json`), and a `/model` pick in any
//! session rewrites that default for every later start. A resume after a
//! reboot then moved each conversation to whatever another session picked
//! last. agy keeps each turn's generation settings in the conversation's
//! SQLite file (`conversations/<id>.db`, table `gen_metadata`, one protobuf
//! row per turn); field 1.21 of a row is the model's label with its effort
//! (`Gemini 4 Neon (High)`), a form `agy --model` takes. The read is
//! read-only and best effort: no file, another schema or a row that does not
//! parse gives `None`, and the resume runs as before.

use std::path::{Path, PathBuf};

/// The conversation file of agy session `id` under home folder `home`.
pub(in crate::cli) fn conversation_db(home: &Path, id: &str) -> PathBuf {
    home.join(".gemini/antigravity-cli/conversations").join(format!("{id}.db"))
}

/// The model label of agy session `id`'s newest turn, from `$HOME`.
pub(in crate::cli) fn last_model_of(id: &str) -> Option<String> {
    let home = std::env::var_os("HOME").filter(|home| !home.is_empty())?;
    last_model(&conversation_db(Path::new(&home), id))
}

/// The label field of a `gen_metadata` row: message 1, field 21.
const LABEL_PATH: [u64; 2] = [1, 21];
/// The longest label taken; a longer one is not a model name.
const LABEL_CAP: usize = 128;
/// How many of the newest rows are tried for a label.
const ROWS_TRIED: u32 = 8;

/// The model label of the newest turn in conversation file `db` that has
/// one. The file is opened read-only; agy may hold it open.
#[cfg(unix)]
pub(in crate::cli) fn last_model(db: &Path) -> Option<String> {
    use rusqlite::{Connection, OpenFlags};
    if !db.is_file() {
        return None;
    }
    let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    let connection = Connection::open_with_flags(db, flags).ok()?;
    let mut statement = connection
        .prepare("SELECT data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx DESC LIMIT ?1")
        .ok()?;
    let rows = statement.query_map([ROWS_TRIED], |row| row.get::<_, Vec<u8>>(0)).ok()?;
    rows.filter_map(Result::ok).find_map(|row| label(&row))
}

/// No conversation files are read off Unix.
#[cfg(not(unix))]
pub(in crate::cli) fn last_model(_db: &Path) -> Option<String> {
    None
}

/// The model label in one `gen_metadata` row: field 1.21, a non-empty line
/// of at most [`LABEL_CAP`] bytes that does not read as a flag.
#[cfg_attr(not(unix), allow(dead_code))]
pub(in crate::cli) fn label(row: &[u8]) -> Option<String> {
    let message = last_bytes(row, LABEL_PATH[0])?;
    let label = std::str::from_utf8(last_bytes(message, LABEL_PATH[1])?).ok()?;
    let fits = !label.is_empty()
        && label.len() <= LABEL_CAP
        && !label.starts_with('-')
        && !label.chars().any(char::is_control);
    fits.then(|| label.to_owned())
}

/// The last length-delimited value of field `number` in protobuf message
/// `message` (the last one wins, as in protobuf); `None` when the message
/// does not parse or has no such field.
fn last_bytes(message: &[u8], number: u64) -> Option<&[u8]> {
    let mut rest = message;
    let mut found = None;
    while !rest.is_empty() {
        let (key, after) = varint(rest)?;
        rest = match key & 7 {
            0 => varint(after)?.1,
            1 => after.get(8..)?,
            5 => after.get(4..)?,
            2 => {
                let (length, after) = varint(after)?;
                let length = usize::try_from(length).ok()?;
                let value = after.get(..length)?;
                if key >> 3 == number {
                    found = Some(value);
                }
                after.get(length..)?
            }
            _ => return None,
        };
    }
    found
}

/// A protobuf varint at the start of `bytes` and the bytes after it.
fn varint(bytes: &[u8]) -> Option<(u64, &[u8])> {
    let mut value = 0u64;
    for (index, byte) in bytes.iter().enumerate().take(10) {
        value |= u64::from(byte & 0x7f) << (7 * index);
        if byte & 0x80 == 0 {
            return Some((value, bytes.get(index + 1..)?));
        }
    }
    None
}

#[cfg(test)]
#[path = "agy_model_tests.rs"]
mod tests;
