//! The outbox's reserve file ([`RESERVE_BYTES`]), split from `outbox.rs`.

use std::path::{Path, PathBuf};

/// The outbox's reserve: a file beside `outbox.json` that a write failing for a full disk gives
/// back, then tries again once (RFD 0049 R6, leg `disk`). The store's journal keeps its own
/// reserve and gives it up when the disk fills; a send must not fail in the instant that
/// takes, nor depend on which of them wrote first.
pub(super) const RESERVE_BYTES: u64 = if cfg!(test) { 16 << 10 } else { 512 << 10 };

/// The outbox's reserve file, beside `outbox.json` at `path`.
pub(crate) fn reserve_path(path: &Path) -> PathBuf {
    path.with_extension("reserve")
}

/// Writes the reserve whole (allocated, so its removal frees that much) when the disk has four
/// times its size free. False when it did not.
pub(super) fn make_reserve(path: &Path) -> bool {
    let file = reserve_path(path);
    if crate::recovery::space(path).is_some_and(|s| s.free < 4 * RESERVE_BYTES) {
        return false;
    }
    let made = (|| -> std::io::Result<()> {
        use std::io::Write;
        let mut f = crate::home_fs::create_file(&file)?;
        f.write_all(&vec![0u8; usize::try_from(RESERVE_BYTES).unwrap_or(0)])?;
        f.sync_all()
    })();
    if made.is_err() {
        let _ = crate::home_fs::remove_file(&file);
    }
    made.is_ok()
}
