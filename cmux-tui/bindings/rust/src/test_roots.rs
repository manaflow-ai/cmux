//! Unique, short temporary roots for socket tests. A test keeps its runtime
//! directory layout below its own root, never at a shared `/tmp` path that a
//! leftover from another run or user can block (mode 000, another owner).

use std::path::{Path, PathBuf};

/// A fresh, short temporary directory, removed on drop.
pub(crate) struct TempRoot(PathBuf);

impl TempRoot {
    /// A fresh 0700 directory `/tmp/XXXXXX` (mkdtemp), for a test that lays
    /// out the product's full hashed socket path below it:
    /// `<root>/cmux-tui-hashed-<uid>/<64 hex>.sock`, 101 bytes for uid 501,
    /// inside the macOS `sun_path` (104 with its NUL). The product's own
    /// fallback, `/tmp/cmux-tui-hashed-<uid>/<64 hex>.sock`, is 94 bytes. A
    /// root below `TMPDIR`, or `/tmp/cs<pid>-<n>`, does not fit on macOS.
    ///
    /// The root is `/tmp/XXXX` (four random characters), not mkdtemp's six:
    /// a runner user with a ten-digit uid (4294967295 at most) needs the
    /// whole path inside Linux's 107 usable `sun_path` bytes, and
    /// `/tmp/XXXXXX/cmux-tui-hashed-<10 digits>/<64 hex>.sock` is 108.
    pub(crate) fn short() -> Self {
        const ALPHABET: &[u8] = b"abcdefghijklmnopqrstuvwxyz0123456789";
        for _ in 0..64 {
            let mut random = [0u8; 4];
            getrandom::fill(&mut random).expect("random bytes for a temp root name");
            let name: String = random
                .iter()
                .map(|byte| ALPHABET[usize::from(*byte) % ALPHABET.len()] as char)
                .collect();
            let path = PathBuf::from(format!("/tmp/{name}"));
            use std::os::unix::fs::DirBuilderExt;
            match std::fs::DirBuilder::new().mode(0o700).create(&path) {
                Ok(()) => return Self(path),
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(error) => panic!("create {}: {error}", path.display()),
            }
        }
        panic!("no free /tmp/XXXX root after 64 tries");
    }

    pub(crate) fn path(&self) -> &Path {
        &self.0
    }
}

#[cfg(test)]
mod tests {
    use super::TempRoot;

    /// Detector: the hashed socket path below a short root fits `sun_path`
    /// (107 bytes on Linux) for the longest uid, so a runner user with a
    /// long uid cannot push the SDK tests onto their `/tmp` fallback.
    #[test]
    fn short_root_fits_the_hashed_socket_path_for_a_ten_digit_uid() {
        let root = TempRoot::short();
        let longest = root
            .path()
            .join("cmux-tui-hashed-4294967295")
            .join(format!("{}.sock", "f".repeat(64)));
        assert!(longest.as_os_str().len() <= 107, "{longest:?} is too long");
    }
}

impl Drop for TempRoot {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
