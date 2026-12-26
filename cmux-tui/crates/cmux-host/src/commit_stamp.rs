//! The commit time a cmux binary carries as text: `acpmux-commit-time=<Unix seconds>;`
//! (acpmux-build-id's `COMMIT_STAMP`; 0 when the build could not tell). Read from the file's
//! bytes, so a build says how new it is without running.

use std::fs::File;
use std::io::{self, Read as _};
use std::path::Path;

/// The first whole stamp in `bytes`; None without one.
pub fn embedded(bytes: &[u8]) -> Option<u64> {
    const KEY: &[u8] = b"acpmux-commit-time=";
    let mut from = 0;
    while let Some(i) = memchr::memmem::find(bytes.get(from..)?, KEY) {
        let start = from.saturating_add(i).saturating_add(KEY.len());
        let rest = bytes.get(start..)?;
        let digits = rest.iter().take_while(|b| b.is_ascii_digit()).count();
        if digits > 0 && rest.get(digits) == Some(&b';') {
            return std::str::from_utf8(rest.get(..digits)?).ok()?.parse().ok();
        }
        from = start;
    }
    None
}

/// [`embedded`] of the file at `path`, read in chunks (a stamp split across two chunks is still
/// found).
pub fn of_file(path: &Path) -> io::Result<Option<u64>> {
    const CHUNK: usize = 1 << 20;
    // Longer than any stamp: `acpmux-commit-time=` and a u64 and `;`.
    const OVERLAP: usize = 64;
    let mut file = File::open(path)?;
    let mut window = Vec::with_capacity(CHUNK + OVERLAP);
    loop {
        let read = file.by_ref().take(CHUNK as u64).read_to_end(&mut window)?;
        let found = embedded(&window);
        if found.is_some() || read == 0 {
            return Ok(found);
        }
        window.drain(..window.len().saturating_sub(OVERLAP));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_stamp_is_read_from_a_files_bytes_across_chunk_edges() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("acpmux");
        // The stamp straddles the first 1 MiB chunk's end.
        let mut bytes = vec![b'x'; (1 << 20) - 7];
        bytes.extend_from_slice(b"acpmux-commit-time=1794748257;tail");
        std::fs::write(&path, &bytes).unwrap();
        assert_eq!(of_file(&path).unwrap(), Some(1_794_748_257));
        std::fs::write(&path, b"no stamp here").unwrap();
        assert_eq!(of_file(&path).unwrap(), None);
        assert!(of_file(&dir.path().join("missing")).is_err());
        assert_eq!(embedded(b"acpmux-commit-time=;acpmux-commit-time=5;"), Some(5));
    }
}
