//! [`write_atomic_if_changed`]: a checkpoint saved again with what it holds is left alone.

use anyhow::Result;
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex, PoisonError};

/// [`write_atomic`] that leaves `path` alone when it holds `bytes` already: no new file, no
/// rename, no fseventsd path. For a checkpoint its writer saves again on every restart or load
/// with what it read (restore points, inbox points, adoption checkpoints: 1,316 inbox points up
/// to 24 MB each rewritten unchanged in 11 s, 2026-12-12).
///
/// Whether it holds them is told by the digest of what this process last read from it
/// ([`note_read`]) or wrote to it, while the file is still that one: never by reading it back. A
/// compare that read it back read a god chat's adoption checkpoint (tens of MB) again on every
/// restart, so the restart's read grew with the chat (degenerate lab god_chat, run 49060444925:
/// god 25.2 MB against small 20.1 MB). A file this process does not know is written.
pub fn write_atomic_if_changed(path: &Path, bytes: &[u8]) -> Result<()> {
    crate::disk_writer::settle(path);
    let digest = Digest::of(bytes);
    // One writer of a path at a time, so the file it stats after its rename is its own.
    let _writing = WRITING[stripe(path)].lock().unwrap_or_else(PoisonError::into_inner);
    if holds(path, &digest) {
        return Ok(());
    }
    forget(path);
    crate::config::write_atomic_now(path, bytes)?;
    if let Some(identity) = Identity::of(path) {
        remember(path, identity, digest);
    }
    Ok(())
}

/// `read`'s bytes of `path`, noted as what it holds when the file was the same one before and
/// after the read: a save of the same bytes to it is then left alone.
pub(super) fn read_noted(
    path: &Path,
    read: impl FnOnce(&Path) -> Option<Vec<u8>>,
) -> Option<Vec<u8>> {
    let before = Identity::of(path);
    let bytes = read(path)?;
    if let Some(identity) = before.filter(|b| b.len == bytes.len() as u64)
        && Identity::of(path) == Some(identity)
    {
        remember(path, identity, Digest::of(&bytes));
    }
    Some(bytes)
}

/// `name` in chat `id`'s folder `dir`, written only when it changed. A chat whose folder went
/// away (a delete) gets no file of its own again. Read in the held home, never by path (#41721
/// review F1).
pub(super) fn save_in_chat_folder(dir: &Path, id: &str, name: &str, bytes: &[u8]) -> Result<()> {
    let folder = crate::home_fs::symlink_metadata(dir).is_ok_and(|m| m.file_type().is_dir());
    anyhow::ensure!(folder, "no folder for {id}");
    write_atomic_if_changed(&dir.join(name), bytes)
}

/// The SHA-256 of a file's bytes, with their length.
#[derive(Clone, Copy, PartialEq, Eq)]
struct Digest {
    len: u64,
    sha256: [u8; 32],
}

impl Digest {
    fn of(bytes: &[u8]) -> Self {
        let sha = ring::digest::digest(&ring::digest::SHA256, bytes);
        let mut sha256 = [0; 32];
        sha256.copy_from_slice(sha.as_ref());
        Self { len: bytes.len() as u64, sha256 }
    }
}

/// Which file a path named when its bytes were known: a rename over it, or a write in place,
/// changes one of these.
#[derive(Clone, Copy, PartialEq, Eq)]
#[cfg_attr(not(unix), allow(dead_code))]
struct Identity {
    dev: u64,
    ino: u64,
    len: u64,
    mtime: (i64, i64),
    ctime: (i64, i64),
}

impl Identity {
    /// None where a file's inode is not read (not Unix): there every save writes.
    #[cfg(not(unix))]
    fn of(_path: &Path) -> Option<Self> {
        None
    }

    #[cfg(unix)]
    fn of(path: &Path) -> Option<Self> {
        use std::os::unix::fs::MetadataExt;
        let m = crate::home_fs::symlink_metadata(path).ok().filter(std::fs::Metadata::is_file)?;
        Some(Self {
            dev: m.dev(),
            ino: m.ino(),
            len: m.len(),
            mtime: (m.mtime(), m.mtime_nsec()),
            ctime: (m.ctime(), m.ctime_nsec()),
        })
    }
}

/// The digest of what each checkpoint file held when this process last read or wrote it whole.
/// One entry a file (three a chat at most): a digest and a stat.
static KNOWN: LazyLock<Mutex<HashMap<PathBuf, (Identity, Digest)>>> =
    LazyLock::new(Default::default);

/// Writers of a path, striped by its hash.
static WRITING: [Mutex<()>; 16] = [const { Mutex::new(()) }; 16];

fn stripe(path: &Path) -> usize {
    use std::hash::{BuildHasher, BuildHasherDefault};
    BuildHasherDefault::<rustc_hash::FxHasher>::default().hash_one(path) as usize % WRITING.len()
}

fn remember(path: &Path, identity: Identity, digest: Digest) {
    if identity.len != digest.len {
        return forget(path);
    }
    KNOWN
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .insert(path.to_owned(), (identity, digest));
}

fn forget(path: &Path) {
    KNOWN.lock().unwrap_or_else(PoisonError::into_inner).remove(path);
}

/// Whether `path` is still the file whose bytes were last known, and they are `digest`'s.
fn holds(path: &Path, digest: &Digest) -> bool {
    let Some(known) = KNOWN.lock().unwrap_or_else(PoisonError::into_inner).get(path).copied()
    else {
        return false;
    };
    known.1 == *digest && Identity::of(path) == Some(known.0)
}

#[cfg(all(test, acpmux_tests_rest))]
mod tests {
    use super::*;
    /// A checkpoint saved again with what it holds is not replaced: same inode, no new path for
    /// fseventsd (2026-12-12). Different bytes still replace it.
    #[cfg(unix)]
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

    /// A file replaced behind the writer's back (another writer, a restore of a backup) is
    /// written again even with bytes it knew there.
    #[test]
    fn a_file_replaced_since_it_was_known_is_written_again() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("inbox-point.json");
        write_atomic_if_changed(&path, b"one").unwrap();
        std::fs::write(dir.path().join("other"), b"two").unwrap();
        std::fs::rename(dir.path().join("other"), &path).unwrap();
        write_atomic_if_changed(&path, b"one").unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"one", "a replaced file is written");
    }

    /// A file this process read whole is left alone by a save of the same bytes. Unix only: an
    /// inode is what says the file is still the one it read, and elsewhere every save writes.
    #[cfg(unix)]
    #[test]
    fn a_file_it_read_is_left_alone() {
        use std::os::unix::fs::MetadataExt;
        let dir = tempfile::tempdir().unwrap();
        let fresh = dir.path().join("restore-point.json");
        std::fs::write(&fresh, b"three").unwrap();
        let read = read_noted(&fresh, |p| std::fs::read(p).ok()).unwrap();
        assert_eq!(read, b"three");
        let ino = std::fs::metadata(&fresh).unwrap().ino();
        write_atomic_if_changed(&fresh, b"three").unwrap();
        let after = std::fs::metadata(&fresh).unwrap().ino();
        assert_eq!(after, ino, "what it read is left alone");
        write_atomic_if_changed(&fresh, b"four!").unwrap();
        assert_eq!(std::fs::read(&fresh).unwrap(), b"four!", "same length, new bytes: written");
    }
}
