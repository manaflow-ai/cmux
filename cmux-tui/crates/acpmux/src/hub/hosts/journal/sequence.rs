//! Prove the last complete host record before replaying entries.

use super::*;

impl Hub {
    /// Largest `hostSeq` logged under host `incarnation`.
    pub(in crate::hub::hosts) fn last_host_seq(&self, session: &Session, incarnation: &str) -> u64 {
        let (from, mut fold) = self.resume_fold(session, incarnation, |f| f.host_seq);
        let _ = self.scan_adoption(session, from, &mut |head| {
            fold.step(head, incarnation);
            true
        });
        // And the `seq` of the record that holds it.
        let (last, at) = (fold.last, fold.at);
        if last > 0 && !self.logs_host_seq(session, at, last) {
            return self.last_host_seq_parsed(session, incarnation);
        }
        last
    }

    /// `last_host_seq` from whole records only: the largest `hostSeq` of the records that follow
    /// the log's last `host_started` of `incarnation` and come before the next `host_started`.
    /// Read back from the end, so it costs the records since that start, not the whole log
    /// (`last_host_seq_parsed_forward` in the tests is the same fold from the start).
    pub(in crate::hub::hosts) fn last_host_seq_parsed(
        &self,
        session: &Session,
        incarnation: &str,
    ) -> u64 {
        // The largest `hostSeq` of the records read since (newer than) the start last passed.
        let mut segment = 0;
        let mut last = 0;
        let _ = self.store.scan_back(&session.id, 0, u64::MAX, &|_, _| false, &mut |e| {
            if e.dir == "mux" && e.kind == "host_started" {
                if e.msg.get("incarnation").and_then(Value::as_str) == Some(incarnation) {
                    last = segment;
                    return false;
                }
                segment = 0;
            } else if host_seq_matches(&e, incarnation)
                && let Some(h) = e.host_seq
            {
                segment = segment.max(h);
            }
            true
        });
        last
    }

    /// Whether record `seq` is whole and logs host entry `host_seq`. A head is read from the
    /// line's bytes; a line a crash cut short reads none of its own, or another record's
    /// `hostSeq`, which a whole-record read skips. Reads back from the end of the records
    /// through `seq` (`record_at`), not `seq`'s segment from its start: a resumed adoption reads
    /// what follows its checkpoint, and up to a segment more here.
    pub(in crate::hub::hosts) fn logs_host_seq(
        &self,
        session: &Session,
        seq: u64,
        host_seq: u64,
    ) -> bool {
        seq > 0 && self.record_at(session, seq).is_some_and(|e| e.host_seq == Some(host_seq))
    }
}
