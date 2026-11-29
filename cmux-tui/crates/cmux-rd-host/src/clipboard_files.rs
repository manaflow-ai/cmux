//! Files over the screen-share clipboard, on disk (both host backends): a received copy's
//! files are written to a fresh folder of this session's ([`Stage`]) and the clipboard then
//! names them (file URLs, `text/uri-list`), as a paste in Finder or a file manager copies
//! them from there. A local copy of files is read from the paths the clipboard names
//! ([`read_paths`]): regular files only, each read whole, all of them within the bound.
//!
//! The folders live under the temp directory (`$TMPDIR/cmux-rd-clipboard`), one per received
//! copy; a session keeps its last [`KEEP`] and removes the older ones it made, so a paste a
//! while later still finds its files and a long session does not fill the disk.

// Off macOS and Linux no backend stages files; the tests do.
#![cfg_attr(not(any(target_os = "macos", target_os = "linux")), allow(dead_code))]

use crate::clipboard::MediaRead;
use cmux_rd_proto::clipboard::{ClipboardFile, ClipboardItem, MAX_CLIPBOARD_FILES};
use std::collections::VecDeque;
use std::path::{Path, PathBuf};

/// Received copies whose folders a session keeps.
pub const KEEP: usize = 4;

/// This session's staged copies, oldest first.
pub struct Stage {
    root: PathBuf,
    made: VecDeque<PathBuf>,
    next: u64,
}

impl Stage {
    /// Stages under `$TMPDIR/cmux-rd-clipboard`.
    pub fn new() -> Self {
        Self::at(std::env::temp_dir().join("cmux-rd-clipboard"))
    }

    pub fn at(root: PathBuf) -> Self {
        Self { root, made: VecDeque::new(), next: 0 }
    }

    /// Writes `files` to a new folder and returns their paths, in order. The names were
    /// checked on receipt (`safe_file_name`: one component), so each lands in the folder.
    pub fn write(&mut self, files: &[ClipboardFile]) -> std::io::Result<Vec<PathBuf>> {
        self.next += 1;
        let dir = self.root.join(format!("{}-{}", std::process::id(), self.next));
        std::fs::create_dir_all(&dir)?;
        let mut paths = Vec::with_capacity(files.len());
        for f in files {
            let path = dir.join(&f.name);
            if path.parent() != Some(dir.as_path()) {
                return Err(std::io::Error::other(format!(
                    "file name {:?} leaves its folder",
                    f.name
                )));
            }
            std::fs::write(&path, &f.data)?;
            paths.push(path);
        }
        self.made.push_back(dir);
        while self.made.len() > KEEP {
            if let Some(old) = self.made.pop_front() {
                // Only a folder this session made.
                let _ = std::fs::remove_dir_all(old);
            }
        }
        Ok(paths)
    }
}

impl Default for Stage {
    fn default() -> Self {
        Self::new()
    }
}

/// The files at `paths` (a local copy) as one item: `None` when none is a regular file
/// (folders are not sent), `TooLarge` past `max` bytes together or too many files.
pub fn read_paths(paths: &[PathBuf], max: usize) -> MediaRead {
    let regular: Vec<&PathBuf> =
        paths.iter().filter(|p| std::fs::metadata(p).is_ok_and(|m| m.is_file())).collect();
    if regular.is_empty() {
        return MediaRead::None;
    }
    let total: u64 =
        regular.iter().filter_map(|p| std::fs::metadata(p).ok()).map(|m| m.len()).sum();
    if regular.len() > MAX_CLIPBOARD_FILES || total > max as u64 {
        return MediaRead::TooLarge(usize::try_from(total).unwrap_or(usize::MAX));
    }
    let mut files = Vec::with_capacity(regular.len());
    let mut read = 0usize;
    for path in regular {
        let Some(name) = file_name(path) else { continue };
        let Ok(data) = std::fs::read(path) else { continue };
        read += data.len();
        // A file that grew since its size was read.
        if read > max {
            return MediaRead::TooLarge(read);
        }
        files.push(ClipboardFile { name, data });
    }
    if files.is_empty() {
        return MediaRead::None;
    }
    MediaRead::Item(ClipboardItem::Files(files))
}

fn file_name(path: &Path) -> Option<String> {
    let name = path.file_name()?.to_str()?;
    cmux_rd_proto::clipboard::safe_file_name(name)
}

/// `file://` URLs of `paths` (percent-encoded), for `text/uri-list` (X11; the Mac writes
/// NSURLs).
#[cfg(any(target_os = "linux", test))]
pub fn file_url(path: &Path) -> String {
    let mut out = String::from("file://");
    for b in path.to_string_lossy().bytes() {
        if b.is_ascii_alphanumeric() || b"/-._~".contains(&b) {
            out.push(char::from(b));
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// The path of a `file://` URL (`file:///a%20b`, `file://localhost/a`); `None` for another
/// scheme or host.
pub fn url_path(url: &str) -> Option<PathBuf> {
    let rest = url.trim().strip_prefix("file://")?;
    let rest = rest.strip_prefix("localhost").unwrap_or(rest);
    if !rest.starts_with('/') {
        return None;
    }
    let bytes = rest.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = std::str::from_utf8(bytes.get(i + 1..i + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    Some(PathBuf::from(String::from_utf8(out).ok()?))
}

#[cfg(test)]
#[path = "clipboard_files_tests.rs"]
mod tests;
