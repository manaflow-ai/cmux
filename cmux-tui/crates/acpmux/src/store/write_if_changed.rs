//! [`write_atomic_if_changed`]: a checkpoint saved again with what it holds is left alone.

use anyhow::Result;
use std::path::Path;

/// [`write_atomic`] that leaves `path` alone when it holds `bytes` already: no new file, no
/// rename, no fseventsd path. For a checkpoint its writer saves again on every restart or load
/// with what it read (restore points, inbox points, adoption checkpoints: 1,316 inbox points up
/// to 24 MB each rewritten unchanged in 11 s, 2026-12-12). A size that differs
/// costs one stat; an equal size, one read, still cheaper than the synced write it saves.
pub fn write_atomic_if_changed(path: &Path, bytes: &[u8]) -> Result<()> {
    crate::disk_writer::settle(path);
    if holds_bytes(path, bytes) {
        return Ok(());
    }
    crate::config::write_atomic_now(path, bytes)
}

/// `name` in chat `id`'s folder `dir`, written only when it changed. A chat whose folder went
/// away (a delete) gets no file of its own again. Read in the held home, never by path (#41721
/// review F1).
pub(super) fn save_in_chat_folder(dir: &Path, id: &str, name: &str, bytes: &[u8]) -> Result<()> {
    let folder = crate::home_fs::symlink_metadata(dir).is_ok_and(|m| m.file_type().is_dir());
    anyhow::ensure!(folder, "no folder for {id}");
    write_atomic_if_changed(&dir.join(name), bytes)
}

/// Whether `path` is a file holding exactly `bytes`.
fn holds_bytes(path: &Path, bytes: &[u8]) -> bool {
    let same_len =
        std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.len() == bytes.len() as u64);
    same_len && std::fs::read(path).is_ok_and(|on_disk| on_disk == bytes)
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    /// A checkpoint saved again with what it holds is not replaced: same inode, no new path for
    /// fseventsd (2026-12-12). Different bytes still replace it.
    #[test]
    fn write_atomic_if_changed_leaves_an_equal_file_alone() {
        use std::os::unix::fs::MetadataExt;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("point.json");
        write_atomic_if_changed(&path, b"one").unwrap();
        let ino = std::fs::metadata(&path).unwrap().ino();
        write_atomic_if_changed(&path, b"one").unwrap();
        assert_eq!(std::fs::metadata(&path).unwrap().ino(), ino, "equal bytes: the file stays");
        write_atomic_if_changed(&path, b"two").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"two");
        assert_ne!(std::fs::metadata(&path).unwrap().ino(), ino, "new bytes replace it");
    }

    /// The bytes this thread read (`rchar`): every `read`, a page-cached one too. The thread's,
    /// not the process's: the tests beside it read in parallel.
    #[cfg(target_os = "linux")]
    fn thread_read() -> u64 {
        let io = std::fs::read_to_string("/proc/thread-self/io").unwrap();
        let line = io.lines().find(|l| l.starts_with("rchar:")).unwrap();
        line["rchar:".len()..].trim().parse().unwrap()
    }

    /// An equal save reads none of the file back: a god chat's restart saves its adoption
    /// checkpoint (tens of MB) again, and a compare that read it whole made the restart's read
    /// grow with the chat (degenerate lab, run 49060444925: god 25.2 MB against small 20.1 MB,
    /// over 1.2x). Its bytes are known from the read or write before it.
    #[cfg(target_os = "linux")]
    #[test]
    fn an_equal_save_reads_none_of_the_file() {
        use std::os::unix::fs::MetadataExt;
        const BIG: usize = 8 << 20;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("adoption-checkpoint.json");
        let bytes: Vec<u8> = (0..BIG).map(|i| (i % 251) as u8).collect();
        write_atomic_if_changed(&path, &bytes).unwrap();
        let ino = std::fs::metadata(&path).unwrap().ino();
        let read = thread_read();
        write_atomic_if_changed(&path, &bytes).unwrap();
        let again = thread_read() - read;
        assert_eq!(std::fs::metadata(&path).unwrap().ino(), ino, "equal bytes: the file stays");
        assert!(again < (BIG / 8) as u64, "an equal save read {again} B of an {BIG} B file");
    }
}
