//! Checkpoint and open-work folds, including the shutdown-cancellable path.

use super::super::checkpoint::{Checkpoint, Folds, UNSTARTED};
use super::super::*;
use super::{Fold, Reads, WorkFold, open_work_reads};
use crate::store::RecordHead;

impl Hub {
    /// `open_work` as `fold` says, and with `Fold::Resume { settled: Some(_) }` the checkpoint the
    /// next adoption may resume from: every fold of the adoption (`Folds`) at the last record
    /// that is sure to be whole and that no later read parses otherwise.
    pub(super) fn fold_open_work(
        &self,
        session: &Session,
        incarnation: &str,
        fold: Fold,
    ) -> (OpenWork, Option<Checkpoint>) {
        self.fold_open_work_until(session, incarnation, fold, || false)
    }

    /// [`Self::fold_open_work`] with a cancellation check for background checkpoint folds.
    /// Checking every 1024 records keeps a shutdown from waiting on a long chat while avoiding
    /// a shutdown-plan lock on every record in the normal path.
    fn fold_open_work_until(
        &self,
        session: &Session,
        incarnation: &str,
        fold: Fold,
        should_stop: impl Fn() -> bool,
    ) -> (OpenWork, Option<Checkpoint>) {
        if should_stop() {
            return (OpenWork::default(), None);
        }
        let stamp = self.store.log_stamp(&session.id).ok();
        let (reads, resume, settled) = match fold {
            Fold::Whole(reads) => (reads, false, None),
            Fold::Resume { settled } => (open_work_reads as Reads, true, settled),
        };
        // Only the log's last turn can be open when the scan ends: an earlier turn's records
        // (most of a long log) are folded away at its `turn_result`. Found from the end, on the
        // heads of the records after that turn's marker.
        let (mut last_turn, mut last_turn_starts) = (0, false);
        let _ = self.store.scan_back(
            &session.id,
            0,
            u64::MAX,
            &|dir, kind| dir != b"mux" || !matches!(kind, b"turn_started" | b"turn_result"),
            // A line whose head does not read reaches here unskipped.
            &mut |e| {
                if e.dir == "mux" && matches!(e.kind.as_str(), "turn_started" | "turn_result") {
                    (last_turn, last_turn_starts) = (e.seq, e.kind == "turn_started");
                    return false;
                }
                true
            },
        );
        let inputs = self.fold_inputs(session);
        // A record of the last turn is parsed while it is open, and was not by a fold that
        // knew a later last turn: a checkpoint ends before an open last turn's start, so each
        // record it holds was read as every later fold reads it.
        let turn_bound = if last_turn_starts { last_turn - 1 } else { u64::MAX };
        let mut resumed = resume
            .then(|| self.adoption_checkpoint(session, incarnation, &inputs))
            .flatten()
            .filter(|c| c.seq <= turn_bound);
        // The process table it kept goes on beside the work (`keep_processes`).
        let resumed_processes = resumed.as_mut().and_then(|c| {
            let seq = c.seq;
            c.processes.take().filter(|p| p.through <= seq)
        });
        // Beside them, while saving a checkpoint, the folds of an incarnation not started yet,
        // which the next host's first adoption resumes from (`checkpoint.rs` `unstarted`).
        let unstarted_too = resume && settled.is_some() && incarnation != UNSTARTED;
        let ((from, next), folds, mut unstarted) = match resumed {
            Some(c) => {
                let unstarted = c.unstarted.filter(|_| unstarted_too);
                // Saved before this fold kept them: read from the start.
                if unstarted_too && unstarted.is_none() {
                    ((0, None), Folds::new(&inputs), Some(Folds::new(&inputs)))
                } else {
                    ((c.seq + 1, c.next), c.folds, unstarted)
                }
            }
            None => ((0, None), Folds::new(&inputs), unstarted_too.then(|| Folds::new(&inputs))),
        };
        // The last record a checkpoint may hold.
        let bound = settled.map(|settled| settled.min(turn_bound));
        let mut folded = from.saturating_sub(1);
        // Where the line of `folded` is, when the scan read it in place.
        let mut folded_at = None;
        let mut kept: Option<(u64, Option<crate::store::LinePos>, Folds, Option<Folds>)> = None;
        // Past the bound only the work fold, which `finish` takes, steps on: the other folds (and
        // the unstarted ones) are the checkpoint's, kept as they were at the bound. Copied whole
        // there, the folds and the unstarted folds beside them held four subagent trees at once:
        // the background fold's peak in a 1 GB god chat (`stress::god_chat`, dhat).
        let mut folds = Some(folds);
        let mut past: Option<WorkFold> = None;
        let mut cancelled = false;
        let mut visit = |head: &RecordHead<'_>, at: Option<crate::store::LinePos>| {
            if head.seq & 1023 == 0 && should_stop() {
                cancelled = true;
                return false;
            }
            if let Some(bound) = bound
                && kept.is_none()
                && head.seq > bound
                && let Some(whole) = folds.take()
            {
                past = Some(whole.work.clone());
                kept = Some((folded, at, whole, unstarted.take()));
            }
            if let Some(whole) = folds.as_mut() {
                whole.step(head, incarnation, &inputs, reads, last_turn);
                if let Some(unstarted) = unstarted.as_mut() {
                    unstarted.step(head, UNSTARTED, &inputs, reads, last_turn);
                }
            } else if let Some(work) = past.as_mut() {
                work.step(head, incarnation, &inputs, reads, last_turn);
            }
            if head.seq >= folded {
                (folded, folded_at) = (head.seq, at);
            }
            true
        };
        // A host not started yet, from the log's start (no checkpoint yet: a daemon's first load
        // of a long chat, `checkpoint_after_load`): no record is its own, so a fold steps only
        // its starts, turns, permissions and subagents (`open_work_reads`, `seed_step`), and
        // every record of the open last turn. The rest is passed as it is, so the closed
        // segments are read from their kind copies, which hold those. Read whole, the first
        // start of a 1 GB god chat read 1.08 GB more in the background (`stress::god_chat`).
        let scanned = if resume && incarnation == UNSTARTED && from == 0 {
            let raw_from = if last_turn_starts { last_turn } else { u64::MAX };
            self.store.scan_adoption_heads(&session.id, raw_from, &mut visit)
        } else {
            self.store.scan_heads_from(&session.id, from, next, &mut visit)
        };
        if cancelled {
            return (OpenWork::default(), None);
        }
        // Kept at the end (the usual adoption: no record past the settled one): the folds move
        // into the checkpoint and only the work fold, which `finish` takes, is copied. The
        // whole copy (the subagent tree is MBs in a long chat) was the restart's peak. It names
        // its own last line, so the next fold starts past it (`scan_heads_from`).
        let work_fold = match folds {
            Some(whole) if bound.is_some() => {
                let work_fold = whole.work.clone();
                kept = Some((folded, folded_at, whole, unstarted));
                work_fold
            }
            Some(whole) => whole.work,
            // Taken at the bound: the work fold stepped on alone.
            None => past.unwrap_or_default(),
        };
        let (mut work, host_seq_at) = work_fold.finish(scanned.is_err());
        work.processes = resumed_processes;
        work.read_from = from;
        // A line cut short showed it: the whole records decide, as before.
        if let Some(seq) = host_seq_at
            && !self.logs_host_seq(session, seq, work.last_host_seq)
        {
            return (self.open_work_reading(session, incarnation, |_, _, _| true), None);
        }
        // None when the log could not be read to its end, or when it is the one resumed from.
        let checkpoint = kept
            .filter(|(seq, ..)| *seq > 0 && *seq >= from && scanned.is_ok())
            .and_then(|(seq, next, folds, unstarted)| {
                // An unstarted fold's own checkpoint is its own unstarted one too: marked so, not
                // copied (the save left the copy out anyway).
                if incarnation == UNSTARTED {
                    return Some(
                        Checkpoint::new(seq, next, incarnation, inputs, folds, None, stamp?)
                            .unstarted_is_folds(),
                    );
                }
                Some(Checkpoint::new(seq, next, incarnation, inputs, folds, unstarted, stamp?))
            });
        work.resolve_early_owners(self, session);
        (work, checkpoint)
    }
    /// `incarnation`'s checkpoint through `settled` (the log's last seq while no append ran),
    /// with the folds of an incarnation not started yet beside it: what
    /// `prime_adoption_checkpoint` saves.
    pub(in crate::hub::hosts) fn fold_checkpoint(
        &self,
        session: &Session,
        incarnation: &str,
        settled: u64,
    ) -> Option<Checkpoint> {
        self.fold_checkpoint_reading(session, incarnation, settled).0
    }

    /// [`Self::fold_checkpoint`] and how many records the fold read: past the checkpoint it
    /// resumed, only those since.
    pub(in crate::hub::hosts) fn fold_checkpoint_reading(
        &self,
        session: &Session,
        incarnation: &str,
        settled: u64,
    ) -> (Option<Checkpoint>, u64) {
        self.fold_checkpoint_reading_until(session, incarnation, settled, || self.shutting_down())
    }

    /// [`Self::fold_checkpoint_reading`] with an explicit cancellation check for tests and
    /// callers that own a more specific shutdown signal.
    pub(in crate::hub::hosts) fn fold_checkpoint_reading_until(
        &self,
        session: &Session,
        incarnation: &str,
        settled: u64,
        should_stop: impl Fn() -> bool,
    ) -> (Option<Checkpoint>, u64) {
        if should_stop() {
            return (None, 0);
        }
        let stop = &should_stop;
        let (mut work, checkpoint) = self.fold_open_work_until(
            session,
            incarnation,
            Fold::Resume { settled: Some(settled) },
            stop,
        );
        if checkpoint.is_none() && should_stop() {
            return (None, 0);
        }
        let read = settled.saturating_add(1).saturating_sub(work.read_from);
        (self.keep_processes(session, &mut work, checkpoint), read)
    }
}
