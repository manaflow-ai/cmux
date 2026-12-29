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
    let _writing =
        WRITING.get(stripe(path)).map(|m| m.lock().unwrap_or_else(PoisonError::into_inner));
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

/// Most checkpoint file digests kept across the process: covers >1,300 active chats with all
/// three checkpoint files while preventing unbounded growth across deleted/temp directories.
const MAX_KNOWN: usize = 4096;

struct KnownCache {
    entries: HashMap<PathBuf, (Identity, Digest, u64)>,
    clock: u64,
    cap: usize,
}

impl Default for KnownCache {
    fn default() -> Self {
        Self::with_cap(MAX_KNOWN)
    }
}

impl KnownCache {
    fn with_cap(cap: usize) -> Self {
        Self { entries: HashMap::new(), clock: 0, cap }
    }

    fn tick(&mut self) -> u64 {
        self.clock = self.clock.wrapping_add(1);
        self.clock
    }

    fn insert(&mut self, path: &Path, identity: Identity, digest: Digest) {
        if self.cap == 0 {
            return;
        }
        if !self.entries.contains_key(path) && self.entries.len() >= self.cap {
            let drop_count = (self.cap / 16).max(1).min(self.entries.len());
            let mut stamps: Vec<u64> = self.entries.values().map(|e| e.2).collect();
            let (_, cutoff, _) = stamps.select_nth_unstable(drop_count.saturating_sub(1));
            let cutoff = *cutoff;
            self.entries.retain(|_, e| e.2 > cutoff);
            while self.entries.len() >= self.cap {
                let Some(oldest) = self.entries.keys().next().cloned() else { break };
                self.entries.remove(&oldest);
            }
        }
        let used = self.tick();
        self.entries.insert(path.to_owned(), (identity, digest, used));
    }

    fn get(&mut self, path: &Path) -> Option<(Identity, Digest)> {
        let used = self.tick();
        let entry = self.entries.get_mut(path)?;
        entry.2 = used;
        Some((entry.0, entry.1))
    }

    fn remove(&mut self, path: &Path) {
        self.entries.remove(path);
    }
}

/// The digest of what each checkpoint file held when this process last read or wrote it whole.
/// One entry a file (three a chat at most): a digest and a stat.
static KNOWN: LazyLock<Mutex<KnownCache>> = LazyLock::new(Default::default);

/// Writers of a path, striped by its hash.
static WRITING: [Mutex<()>; 16] = [const { Mutex::new(()) }; 16];

fn stripe(path: &Path) -> usize {
    use std::hash::{BuildHasher, BuildHasherDefault};
    usize::try_from(BuildHasherDefault::<rustc_hash::FxHasher>::default().hash_one(path) & 0xF)
        .unwrap_or(0)
}

fn remember(path: &Path, identity: Identity, digest: Digest) {
    if identity.len != digest.len {
        return forget(path);
    }
    KNOWN.lock().unwrap_or_else(PoisonError::into_inner).insert(path, identity, digest);
}

fn forget(path: &Path) {
    KNOWN.lock().unwrap_or_else(PoisonError::into_inner).remove(path);
}

/// Drops cached digests for a deleted chat folder's checkpoint files.
pub(in crate::store) fn forget_session_dir(dir: &Path) {
    let mut known = KNOWN.lock().unwrap_or_else(PoisonError::into_inner);
    for name in [super::ADOPTION_CHECKPOINT, super::RESTORE_POINT, super::INBOX_POINT] {
        known.remove(&dir.join(name));
    }
}

/// Whether `path` is still the file whose bytes were last known, and they are `digest`'s.
fn holds(path: &Path, digest: &Digest) -> bool {
    let Some(known) = KNOWN.lock().unwrap_or_else(PoisonError::into_inner).get(path) else {
        return false;
    };
    known.1 == *digest && Identity::of(path) == Some(known.0)
}

#[cfg(test)]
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

    #[test]
    fn known_cache_is_bounded_and_keeps_hot_entries() {
        let mut cache = KnownCache::with_cap(4);
        let id = Identity { dev: 1, ino: 1, len: 3, mtime: (0, 0), ctime: (0, 0) };
        let digest = Digest::of(b"abc");
        let hot = PathBuf::from("/tmp/hot-point.json");
        cache.insert(&hot, id, digest);
        for i in 0..8 {
            let _ = cache.get(&hot);
            cache.insert(&PathBuf::from(format!("/tmp/cold-{i}.json")), id, digest);
        }
        assert!(cache.entries.len() <= 4, "KnownCache grew to {}", cache.entries.len());
        assert!(cache.get(&hot).is_some(), "hot entry must survive cold eviction");
        assert!(cache.get(Path::new("/tmp/cold-0.json")).is_none(), "oldest cold entry evicted");
    }

    #[cfg(unix)]
    #[test]
    fn forget_session_dir_drops_only_that_sessions_checkpoints() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("chat-a");
        let b = dir.path().join("chat-b");
        std::fs::create_dir_all(&a).unwrap();
        std::fs::create_dir_all(&b).unwrap();
        let a_restore = a.join(super::super::RESTORE_POINT);
        let a_inbox = a.join(super::super::INBOX_POINT);
        let b_restore = b.join(super::super::RESTORE_POINT);
        write_atomic_if_changed(&a_restore, b"a1").unwrap();
        write_atomic_if_changed(&a_inbox, b"a2").unwrap();
        write_atomic_if_changed(&b_restore, b"b1").unwrap();

        forget_session_dir(&a);
        let mut known = KNOWN.lock().unwrap_or_else(PoisonError::into_inner);
        assert!(known.get(&a_restore).is_none());
        assert!(known.get(&a_inbox).is_none());
        assert!(known.get(&b_restore).is_some(), "other chat's checkpoint stays cached");
    }
}
