//! The carried working set, attached on arrival (RFD 0181 B7 step 20, T9: "turn-start reads
//! stay local after a move or wake"). A chat's manifest keeps the files in its folder its
//! turns' prefetch attached (`session_manifest::keep_prefetched`, step 19). The first turn a
//! daemon runs of the chat (the target of a move, a same-folder fork, a chat woken after a
//! restart) attaches that set again, read from the chat's folder here, in the same prefetch
//! block as the files its prompt names (`prefetch.rs`), so the agent does not read them again
//! to find its place. At most once per chat per daemon ([`Hub::arrival_set`]).
//!
//! Counted per daemon in `_acpmux/info`'s `manifestArrival` (`session_manifest::arrival_shown`):
//! the carried files attached, and those the turn then did not read again, the re-reads saved.
//! Counts only, never a path. Off unless `ACPMUX_SESSION_MANIFEST=1`, and only while prefetch is.
//!
//! Leo, 2026-11-25: "Ok well we can't be letting important rfds like that take breaks unless I
//! put in fleet wide pauses, esp when this is stuff that materially improves the app"

use std::path::Path;

use super::{Plan, Ref};

/// The carried files as prompt references: whole files, cued, so a later prompt fetches them
/// as a first does. Relative to the chat's folder, resolved under it.
pub(super) fn refs(carried: &[String]) -> impl Iterator<Item = Ref> + '_ {
    carried.iter().map(|path| Ref { path: path.clone(), lines: None, cued: true })
}

/// The canonical paths of `plan`'s files that came from `carried` (relative to `folder`).
pub(super) fn attached(plan: &Plan, folder: Option<&Path>, carried: &[String]) -> Vec<String> {
    let Some(folder) = folder.filter(|_| !carried.is_empty()) else { return Vec::new() };
    plan.files
        .iter()
        .filter(|f| {
            f.path
                .strip_prefix(folder)
                .ok()
                .and_then(Path::to_str)
                .is_some_and(|rel| carried.iter().any(|c| c == rel))
        })
        .map(|f| f.path.to_string_lossy().into_owned())
        .collect()
}

impl crate::hub::Hub {
    /// The working set `session`'s manifest carries, for this daemon's first turn of it; empty
    /// on every later turn, with the switch off, or when its manifest holds for another folder.
    pub(super) fn arrival_set(&self, session: &crate::hub::Session) -> Vec<String> {
        if !crate::session_manifest::on() {
            return Vec::new();
        }
        let mut slot = session.prefetch.lock().unwrap_or_else(|e| e.into_inner());
        if std::mem::replace(&mut slot.arrival_looked, true) {
            return Vec::new();
        }
        drop(slot);
        session.read_meta(|m| {
            crate::session_manifest::arrival_set(true, m.manifest.as_ref(), Path::new(&m.cwd))
        })
    }
}

#[cfg(test)]
#[path = "prefetch_arrival_tests.rs"]
mod tests;
