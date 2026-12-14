//! A large body read that goes on where it stopped (PROTOCOL.md "Lanes", `body`; the Mac's
//! `file-preview` service). The link under a video or a big file can drop mid-read; the next
//! link asks for the rest, not the whole.
//!
//! The reader keeps one [`Transfer`] per file across links. Each read: open `file-preview`
//! with [`Transfer::args`], give its first frame to [`Transfer::header`] (which says whether
//! the bytes that follow go on at the end of what is kept, or start over), then count each
//! chunk with [`Transfer::bytes`] until [`Transfer::done`].
//!
//! The Mac goes on from `offset` only when the file is still the one the earlier read saw (its
//! size and modification time, as that read's header gave them). A Mac before this sends a
//! header without `offset` and the whole file: the read starts over, as before.

use serde_json::{Value, json};

/// How the bytes after a header relate to what the reader keeps.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Start {
    /// They go on at the end of the kept bytes.
    Resume,
    /// They are the file from its start: drop what was kept.
    Restart,
}

/// Why a read cannot go on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BodyError {
    /// The first frame was not the header.
    BadHeader,
    /// More bytes came than the header's size: the file changed under the read.
    Changed,
}

/// One file's read, across links.
#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Transfer {
    size: Option<u64>,
    modified: Option<u64>,
    have: u64,
}

impl Transfer {
    pub fn new() -> Self {
        Self::default()
    }

    /// The `file-preview` channel's args for the next read of `path`: with `offset` and
    /// `modified` once a read got somewhere. The values are text, as a phone's channel args
    /// are.
    pub fn args(&self, path: &str) -> Value {
        match self.modified {
            Some(modified) if self.have > 0 => {
                json!({"path": path, "offset": self.have.to_string(), "modified": modified.to_string()})
            }
            _ => json!({"path": path}),
        }
    }

    /// The first frame of a read: its header.
    pub fn header(&mut self, frame: &[u8]) -> Result<Start, BodyError> {
        let header: Value = serde_json::from_slice(frame).map_err(|_| BodyError::BadHeader)?;
        let size = header.get("size").and_then(Value::as_u64).ok_or(BodyError::BadHeader)?;
        let modified = header.get("modified").and_then(Value::as_u64);
        let offset = header.get("offset").and_then(Value::as_u64);
        let same = self.size == Some(size) && self.modified == modified && modified.is_some();
        let start = if self.have > 0 && same && offset == Some(self.have) {
            Start::Resume
        } else {
            self.have = 0;
            Start::Restart
        };
        // A Mac that answers from an offset the reader did not ask for is not followed.
        if start == Start::Restart && offset.is_some_and(|offset| offset != 0) {
            return Err(BodyError::BadHeader);
        }
        self.size = Some(size);
        self.modified = modified;
        Ok(start)
    }

    /// `count` more bytes arrived.
    pub fn bytes(&mut self, count: u64) -> Result<(), BodyError> {
        let size = self.size.ok_or(BodyError::BadHeader)?;
        if count > size.saturating_sub(self.have) {
            return Err(BodyError::Changed);
        }
        self.have += count;
        Ok(())
    }

    /// Bytes kept so far.
    pub fn have(&self) -> u64 {
        self.have
    }

    /// The file's size, once a header said it.
    pub fn size(&self) -> Option<u64> {
        self.size
    }

    /// Whether every byte is in.
    pub fn done(&self) -> bool {
        self.size == Some(self.have)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn header(size: u64, offset: Option<u64>, modified: Option<u64>) -> Vec<u8> {
        let mut value = json!({"size": size});
        if let Some(offset) = offset {
            value["offset"] = json!(offset);
        }
        if let Some(modified) = modified {
            value["modified"] = json!(modified);
        }
        value.to_string().into_bytes()
    }

    #[test]
    fn a_read_goes_on_from_what_it_kept() {
        let mut transfer = Transfer::new();
        assert_eq!(transfer.args("/a"), json!({"path": "/a"}));
        assert_eq!(transfer.header(&header(100, Some(0), Some(7))), Ok(Start::Restart));
        transfer.bytes(40).unwrap();
        assert!(!transfer.done());
        // The link dropped: the next read asks for the rest.
        assert_eq!(transfer.args("/a"), json!({"path": "/a", "offset": "40", "modified": "7"}));
        assert_eq!(transfer.header(&header(100, Some(40), Some(7))), Ok(Start::Resume));
        transfer.bytes(60).unwrap();
        assert!(transfer.done());
        assert_eq!(transfer.bytes(1), Err(BodyError::Changed));
    }

    #[test]
    fn a_changed_file_or_an_older_mac_starts_over() {
        // The file changed between the reads: the Mac answers from 0.
        let mut transfer = Transfer::new();
        transfer.header(&header(100, Some(0), Some(7))).unwrap();
        transfer.bytes(40).unwrap();
        assert_eq!(transfer.header(&header(120, Some(0), Some(8))), Ok(Start::Restart));
        assert_eq!(transfer.have(), 0);
        assert_eq!(transfer.size(), Some(120));
        // An older Mac: no `offset`, no `modified`, the whole file each time.
        let mut transfer = Transfer::new();
        assert_eq!(transfer.header(&header(100, None, None)), Ok(Start::Restart));
        transfer.bytes(40).unwrap();
        assert_eq!(transfer.args("/a"), json!({"path": "/a"}));
        assert_eq!(transfer.header(&header(100, None, None)), Ok(Start::Restart));
        assert_eq!(transfer.have(), 0);
        // A header from an offset that was not asked for, or no header at all.
        let mut transfer = Transfer::new();
        assert_eq!(transfer.header(&header(100, Some(10), Some(7))), Err(BodyError::BadHeader));
        assert_eq!(transfer.header(b"raw bytes"), Err(BodyError::BadHeader));
    }
}
