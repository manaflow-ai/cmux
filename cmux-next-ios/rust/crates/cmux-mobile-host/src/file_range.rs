//! Which bytes of a file one `file-preview` read sends (PROTOCOL.md `file-preview`, "Ranges").
//!
//! A read was the whole file or nothing: a 5 MB log showed nothing until its last byte, a
//! video's first frame waited for the whole video, and a file opened twice was sent twice.
//! A read may now name a part, and the header says what the file is, so the phone can:
//!
//! - show a first screen (`length`), then read the rest;
//! - go on after a link drop, or seek in a video (`offset` with the `modified` an earlier
//!   header gave: honoured only while the file is still that one);
//! - ask whether its kept copy is still the file (`length` 0: a header and no bytes). The
//!   header's `tag` answers that: it changes whenever the file's bytes may have (its size, its
//!   modification and status-change times to the nanosecond, its inode and volume), so a file
//!   rewritten in place, replaced by another, or put back with an old date is not "the same".
//!
//! A Mac before this ignores the args, sends `{"size"}` alone and the whole file; a phone
//! reads the missing `offset` as "from the start, all of it".
//!
//! `offset` may also be conditioned on the `tag` instead (`if_tag`, as HTTP's `If-Range` on an
//! `ETag`), or on nothing (`if_tag` `*`, as a plain `Range: bytes=N-`): a phone that serves a web
//! page's range request for a file it has not read yet need not ask for a header first. The
//! header still says which file and which bytes came, so a reader checks before it joins two
//! reads. A Mac before this ignores `if_tag` and answers from 0, which the header says.

use serde_json::{Value, json};

/// The part of a file one read sends.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Range {
    /// The first byte sent.
    pub start: u64,
    /// How many bytes are sent.
    pub count: u64,
    /// Whether the phone asked for a length (the header then says the one it gets).
    limited: bool,
}

/// A file's modification time in milliseconds since 1970 (0: unknown).
pub fn modified_millis(metadata: &std::fs::Metadata) -> u64 {
    metadata
        .modified()
        .ok()
        .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
        .map_or(0, |since| u64::try_from(since.as_millis()).unwrap_or(0))
}

/// What a kept copy of a file is checked against: equal tags mean the same bytes, short of a
/// write that also put every time back (which needs root to set the status-change time).
pub fn tag(metadata: &std::fs::Metadata) -> String {
    use std::os::unix::fs::MetadataExt as _;
    format!(
        "{:x}-{:x}-{:x}-{:x}.{:x}-{:x}.{:x}",
        metadata.dev(),
        metadata.ino(),
        metadata.len(),
        metadata.mtime(),
        metadata.mtime_nsec(),
        metadata.ctime(),
        metadata.ctime_nsec()
    )
}

/// A number a phone sent as a JSON number or as text (its channel args are text).
fn arg_u64(args: &Value, key: &str) -> Option<u64> {
    let value = args.get(key)?;
    value.as_u64().or_else(|| value.as_str()?.parse().ok())
}

impl Range {
    /// The whole file.
    pub fn whole(size: u64) -> Self {
        Self { start: 0, count: size, limited: false }
    }

    /// The read `args` ask for of a file of `size` bytes last modified at `modified`: from
    /// `offset` when the phone names the file it read before by `modified` and the offset is
    /// inside it, else from 0; `length` bytes, or to the end.
    pub fn of(args: &Value, size: u64, modified: u64) -> Self {
        Self::of_tagged(args, size, modified, None)
    }

    /// [`Range::of`] for a file whose [`tag`] is `tag`: an `if_tag` arg, when given, rules
    /// instead of `modified`. `offset` is honoured when `if_tag` is this tag, or `*` (whatever
    /// the file is now), and the offset is inside the file; another tag starts from 0.
    pub fn of_tagged(args: &Value, size: u64, modified: u64, tag: Option<&str>) -> Self {
        let honoured = match args.get("if_tag").and_then(Value::as_str) {
            Some(wanted) => wanted == "*" || tag.is_some_and(|tag| tag == wanted),
            None => arg_u64(args, "modified").is_some_and(|seen| seen == modified && modified != 0),
        };
        let start = match arg_u64(args, "offset") {
            Some(offset) if honoured && offset <= size => offset,
            _ => 0,
        };
        let rest = size.saturating_sub(start);
        match arg_u64(args, "length") {
            Some(length) => Self { start, count: length.min(rest), limited: true },
            None => Self { start, count: rest, limited: false },
        }
    }

    /// The read's first frame.
    pub fn header(&self, size: u64, modified: u64) -> String {
        self.header_tagged(size, modified, None)
    }

    /// The read's first frame, with the file's [`tag`].
    pub fn header_tagged(&self, size: u64, modified: u64, tag: Option<&str>) -> String {
        let mut header = json!({"size": size, "offset": self.start, "modified": modified});
        if let Some(tag) = tag {
            header["tag"] = json!(tag);
        }
        if self.limited {
            header["length"] = json!(self.count);
        }
        header.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_plain_read_is_the_whole_file() {
        let range = Range::of(&json!({"path": "/a"}), 100, 7);
        assert_eq!((range.start, range.count), (0, 100));
        assert_eq!(
            serde_json::from_str::<Value>(&range.header(100, 7)).unwrap(),
            json!({"size": 100, "offset": 0, "modified": 7})
        );
    }

    #[test]
    fn a_first_screen_then_the_rest() {
        // Text args, as a phone sends them.
        let first = Range::of(&json!({"length": "40"}), 100, 7);
        assert_eq!((first.start, first.count), (0, 40));
        assert_eq!(
            serde_json::from_str::<Value>(&first.header(100, 7)).unwrap(),
            json!({"size": 100, "offset": 0, "modified": 7, "length": 40})
        );
        let rest = Range::of(&json!({"offset": "40", "modified": "7"}), 100, 7);
        assert_eq!((rest.start, rest.count), (40, 60));
        // A length past the end is cut to the file.
        let seek = Range::of(&json!({"offset": 90, "modified": 7, "length": 50}), 100, 7);
        assert_eq!((seek.start, seek.count), (90, 10));
    }

    #[test]
    fn an_offset_into_another_file_starts_over() {
        // The file changed since the header the phone names, or the phone names none, or the
        // offset is past the end, or the time is unknown: from the start, and the header says so.
        for args in [
            json!({"offset": 40, "modified": 6}),
            json!({"offset": 40}),
            json!({"offset": 101, "modified": 7}),
        ] {
            assert_eq!(Range::of(&args, 100, 7).start, 0, "{args}");
        }
        assert_eq!(Range::of(&json!({"offset": 40, "modified": 0}), 100, 0).start, 0);
    }

    #[test]
    fn an_offset_on_a_tag_or_on_any_file() {
        // `if_tag` the file's tag: from the offset, whatever `modified` says (none here).
        let same = Range::of_tagged(&json!({"offset": "40", "if_tag": "t1"}), 100, 7, Some("t1"));
        assert_eq!((same.start, same.count), (40, 60));
        // `*`: a web page's `Range: bytes=N-` for a file not read yet, no header first.
        let any = Range::of_tagged(&json!({"offset": 90, "if_tag": "*", "length": 50}), 100, 7, Some("t1"));
        assert_eq!((any.start, any.count), (90, 10));
        assert_eq!(
            serde_json::from_str::<Value>(&any.header_tagged(100, 7, Some("t1"))).unwrap(),
            json!({"size": 100, "offset": 90, "modified": 7, "tag": "t1", "length": 10})
        );
        // Another tag, an offset past the end, or no tag known: from the start, as the header
        // says; an `if_tag` rules over a `modified` that still matches.
        for (args, tag) in [
            (json!({"offset": 40, "if_tag": "t0"}), Some("t1")),
            (json!({"offset": 40, "if_tag": "t0", "modified": 7}), Some("t1")),
            (json!({"offset": 101, "if_tag": "*"}), Some("t1")),
            (json!({"offset": 40, "if_tag": "t1"}), None),
        ] {
            assert_eq!(Range::of_tagged(&args, 100, 7, tag).start, 0, "{args}");
        }
        // Without `if_tag` the `modified` rule stands, a bare offset included.
        assert_eq!(Range::of_tagged(&json!({"offset": 40, "modified": 7}), 100, 7, Some("t1")).start, 40);
        assert_eq!(Range::of_tagged(&json!({"offset": 40}), 100, 7, Some("t1")).start, 0);
    }

    #[test]
    fn a_tag_changes_when_the_file_does() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("a.txt");
        std::fs::write(&path, "one").unwrap();
        let first = std::fs::metadata(&path).unwrap();
        assert_eq!(tag(&first), tag(&std::fs::metadata(&path).unwrap()));
        // Same size, and the old modification time put back: still another file.
        // (Past one tick of a Linux filesystem's clock; APFS stamps to the nanosecond.)
        std::thread::sleep(std::time::Duration::from_millis(50));
        std::fs::write(&path, "two").unwrap();
        let times = std::fs::FileTimes::new().set_modified(first.modified().unwrap());
        std::fs::File::options().write(true).open(&path).unwrap().set_times(times).unwrap();
        let second = std::fs::metadata(&path).unwrap();
        assert_eq!((first.len(), first.modified().unwrap()), (second.len(), second.modified().unwrap()));
        assert_ne!(tag(&first), tag(&second));
        // Replaced by another file of the same name.
        let other = folder.path().join("b.txt");
        std::fs::write(&other, "two").unwrap();
        std::fs::rename(&other, &path).unwrap();
        assert_ne!(tag(&second), tag(&std::fs::metadata(&path).unwrap()));
    }

    #[test]
    fn asking_whether_a_copy_is_current_moves_no_bytes() {
        let check = Range::of(&json!({"length": 0}), 5_000_000, 9);
        assert_eq!(check.count, 0);
        assert_eq!(
            serde_json::from_str::<Value>(&check.header(5_000_000, 9)).unwrap(),
            json!({"size": 5_000_000, "offset": 0, "modified": 9, "length": 0})
        );
    }
}
