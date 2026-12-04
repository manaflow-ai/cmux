//! Every file a push lists, hashed and sized on several threads while the push makes its first
//! round trips to the machine (`push_inner`): by the time it compares the machine's record and
//! sends, each file's SHA-256 and size are ready, read once.

use std::collections::{BTreeMap, HashMap};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use super::local::LocalFile;

/// Most threads that hash at once.
const MOST_THREADS: usize = 8;

/// One file's hash and size, or why it could not be read.
type OneHash = anyhow::Result<(String, u64)>;

/// Each file's hash and size, or why it could not be read ([`beside`]).
pub(super) struct Hashed {
    /// How long hashing took, start to end.
    pub took: Duration,
    by_path: HashMap<String, OneHash>,
}

impl Hashed {
    /// The hash and size of `relative`, taken out; none when it was not listed for hashing.
    pub(super) fn take(&mut self, relative: &str) -> Option<OneHash> {
        self.by_path.remove(relative)
    }

    /// The size of `relative` (0 for one that could not be read: it fails when it is sent).
    pub(super) fn size(&self, relative: &str) -> u64 {
        self.by_path
            .get(relative)
            .and_then(|hashed| hashed.as_ref().ok())
            .map_or(0, |(_, size)| *size)
    }
}

/// Runs `work` on this thread while every one of `files` is hashed and sized on threads of
/// their own; answers both once both are done.
pub(super) fn beside<T>(
    files: &BTreeMap<String, LocalFile>,
    work: impl FnOnce() -> T,
) -> (T, Hashed) {
    std::thread::scope(|scope| {
        let hashing = scope.spawn(|| hash_all(files, super::hash_sized));
        let answer = work();
        let hashed = hashing
            .join()
            .unwrap_or_else(|_| Hashed { took: Duration::ZERO, by_path: HashMap::new() });
        (answer, hashed)
    })
}

/// Hashes every one of `files` with `hash`, a few at once.
pub(super) fn hash_all(
    files: &BTreeMap<String, LocalFile>,
    hash: fn(&LocalFile) -> OneHash,
) -> Hashed {
    let started = Instant::now();
    let files: Vec<(&String, &LocalFile)> = files.iter().collect();
    let threads = std::thread::available_parallelism()
        .map_or(4, std::num::NonZero::get)
        .clamp(1, MOST_THREADS)
        .min(files.len().max(1));
    let next = AtomicUsize::new(0);
    let parts: Vec<Vec<(usize, OneHash)>> = std::thread::scope(|scope| {
        let workers: Vec<_> = (0..threads)
            .map(|_| {
                scope.spawn(|| {
                    let mut done = Vec::new();
                    loop {
                        let at = next.fetch_add(1, Ordering::Relaxed);
                        let Some((_, file)) = files.get(at) else { break };
                        done.push((at, hash(file)));
                    }
                    done
                })
            })
            .collect();
        workers.into_iter().map(|worker| worker.join().unwrap_or_default()).collect()
    });
    let mut by_path = HashMap::with_capacity(files.len());
    for (at, hashed) in parts.into_iter().flatten() {
        if let Some((relative, _)) = files.get(at) {
            by_path.insert((*relative).clone(), hashed);
        }
    }
    Hashed { took: started.elapsed(), by_path }
}

#[cfg(test)]
#[path = "hashes_tests.rs"]
mod tests;
