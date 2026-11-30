//! A machine's `console.log`, bounded.
//!
//! Firecracker writes the guest's serial console to its stdout and stderr, which are this file.
//! The guest controls what it prints, so an unbounded file lets one guest fill the host's disk.
//! The file is opened with `O_APPEND`, so a Firecracker write always lands at its current end,
//! and a sweep ([`trim`]) cuts it back to its last [`KEEP`] bytes once it passes [`MAX`]. A file
//! a Firecracker from before `O_APPEND` still writes is cut too; its next write leaves a hole,
//! which holds no disk.

use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;

/// The size a console log may reach before a sweep cuts it.
pub const MAX: u64 = 4 * 1024 * 1024;

/// What a cut keeps: the end of the log, which is what a failure report shows.
pub const KEEP: u64 = 1024 * 1024;

/// Create (or empty) `path` and return it opened for appending, for Firecracker's stdout and
/// stderr.
pub fn open(path: &Path) -> io::Result<File> {
    File::create(path)?;
    OpenOptions::new().append(true).open(path)
}

/// Cut `path` to its last `keep` bytes if it is over `max`; returns whether it cut. Bytes the
/// guest writes between the read and the cut are lost, which a console can afford.
pub fn trim(path: &Path, max: u64, keep: u64) -> io::Result<bool> {
    let mut f = match OpenOptions::new().read(true).append(true).open(path) {
        Ok(f) => f,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e),
    };
    let len = f.metadata()?.len();
    if len <= max {
        return Ok(false);
    }
    let end = tail_bytes(&mut f, len, keep)?;
    f.set_len(0)?;
    f.write_all(&end)?;
    Ok(true)
}

/// The last `max` bytes of `path` as text (empty if it is missing), read without loading the
/// whole file.
pub fn tail(path: &Path, max: usize) -> String {
    let Ok(mut f) = File::open(path) else { return String::new() };
    let len = f.metadata().map(|m| m.len()).unwrap_or(0);
    let b = tail_bytes(&mut f, len, max as u64).unwrap_or_default();
    String::from_utf8_lossy(&b).into_owned()
}

fn tail_bytes(f: &mut File, len: u64, keep: u64) -> io::Result<Vec<u8>> {
    let from = len.saturating_sub(keep);
    f.seek(SeekFrom::Start(from))?;
    let mut b = Vec::new();
    f.take(keep).read_to_end(&mut b)?;
    Ok(b)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> std::path::PathBuf {
        let d =
            std::env::temp_dir().join(format!("cmux-vmd-console-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d.join("console.log")
    }

    #[test]
    fn a_log_past_its_cap_keeps_only_its_end_and_writes_keep_appending() {
        let p = tmp("cap");
        let mut fc = open(&p).unwrap();
        let line = b"0123456789abcdef";
        for _ in 0..200 {
            fc.write_all(line).unwrap();
        }
        fc.write_all(b"LAST").unwrap();
        assert!(trim(&p, 1024, 100).unwrap());
        let after = std::fs::read(&p).unwrap();
        assert_eq!(after.len(), 100);
        assert!(after.ends_with(b"LAST"));
        // The writer's next byte lands at the new end, not at its old offset.
        fc.write_all(b"NEXT").unwrap();
        let after = std::fs::read(&p).unwrap();
        assert_eq!(after.len(), 104);
        assert!(after.ends_with(b"LASTNEXT"));
        assert_eq!(tail(&p, 8), "LASTNEXT");
        assert!(!trim(&p, 1024, 100).unwrap(), "under the cap: untouched");
        assert!(!trim(&p.with_file_name("missing.log"), 1, 1).unwrap());
        assert_eq!(tail(&p.with_file_name("missing.log"), 8), "");
    }
}
