//! Durable receipts: one JSON line per write, appended and synced before the call answers.
//! Reopening replays them; a torn last line (a crash mid-append) is cut off, never misread.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs::{File, OpenOptions};
use std::io::{self, BufRead, BufReader, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use crate::Call;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Record {
    /// A write's answer, keyed by its operation id.
    Receipt { op_id: String, principal: String, grant_id: String, call: Call, outcome: Value },
    /// The grant lapsed or was revoked; its disposable computer was destroyed.
    Swept { compute: String, grant_id: String },
}

pub struct Ledger {
    path: PathBuf,
    file: File,
}

impl Ledger {
    /// Open (or create) the ledger and return the records already in it.
    pub fn open(path: &Path) -> io::Result<(Self, Vec<Record>)> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let mut file = OpenOptions::new().create(true).read(true).append(true).open(path)?;
        let mut records = Vec::new();
        let mut good_len: u64 = 0;
        {
            let mut reader = BufReader::new(&file);
            let mut line = String::new();
            loop {
                line.clear();
                let n = reader.read_line(&mut line)?;
                if n == 0 || !line.ends_with('\n') {
                    break;
                }
                match serde_json::from_str::<Record>(line.trim_end()) {
                    Ok(record) => records.push(record),
                    Err(_) => break,
                }
                good_len += n as u64;
            }
        }
        if file.metadata()?.len() != good_len {
            file.set_len(good_len)?;
            file.sync_data()?;
        }
        file.seek(SeekFrom::End(0))?;
        Ok((Self { path: path.to_owned(), file }, records))
    }

    pub fn append(&mut self, record: &Record) -> io::Result<()> {
        let mut line = serde_json::to_vec(record).map_err(io::Error::other)?;
        line.push(b'\n');
        self.file.write_all(&line)?;
        self.file.sync_data()
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}
