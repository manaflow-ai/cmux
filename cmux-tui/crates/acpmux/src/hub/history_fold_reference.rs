//! [`HistoryFold`] as it was before #84131 (`perf(acpmux): bound HistoryFold turn ring to
//! O(limit) and eliminate O(N) full-history clones in newest()`), kept as the oracle the ring is
//! checked against, and the check itself. The in-crate property tests and regression replay
//! (below), the fuzz target `history_fold` (`fuzz/fuzz_targets/`) and the worst-case bench
//! (`benches/fastpath_worst_case.rs`) all call [`check_history_input`].
//!
//! The property, after any sequence of records, reads with any limits and fold resets, with a
//! ring cap standing in for `KEEP_TURNS`: `Hub::history_folded`'s answer from the ring (or its
//! whole-log fallback when the ring is short), the old fold's answer, `history_turns`, and the
//! newest `limit` turns of an unbounded fold of every record are all the same turns; and the ring
//! never holds more than its cap.

use super::*;

/// The fold before #84131: every turn in a `Vec`, trimmed to `keep` once it passed `2 * keep`.
struct OldFold {
    fold: HistoryFold,
}

impl OldFold {
    fn new() -> Self {
        Self { fold: HistoryFold::default() }
    }

    /// `HistoryFold::apply` before #84131 with `keep` for `KEEP_TURNS`.
    fn apply(&mut self, e: EventRecord, keep: usize) {
        self.fold.fold_one(e);
        if self.fold.turns.len() > 2 * keep {
            let n = self.fold.turns.len() - keep;
            self.fold.turns.drain(..n);
            self.fold.dropped = true;
        }
    }

    /// `HistoryFold::newest` before #84131: every turn cloned, then the newest `limit` kept.
    fn newest(&self, limit: usize) -> Vec<Value> {
        let open = self.fold.cur.iter().map(|t| Value::Object(t.clone()));
        let all: Vec<Value> = self.fold.turns.iter().cloned().chain(open).collect();
        let n = all.len();
        all.into_iter().skip(n.saturating_sub(limit)).collect()
    }

    /// `Hub::history_folded`'s choice before #84131: None when the fold is short.
    fn held(&self, limit: usize) -> Option<Vec<Value>> {
        let short = self.fold.dropped && limit > self.fold.turns.len();
        (!short).then(|| self.newest(limit))
    }
}

/// `history_turns` before #84131: the whole log folded, every turn kept.
fn history_turns_old(limit: usize, records: &[EventRecord]) -> Vec<Value> {
    let mut whole = OldFold::new();
    for e in records {
        whole.fold.fold_one(e.clone());
    }
    whole.newest(limit)
}

/// The kinds a record can have: the summary's, the timing's, and one neither reads.
fn kinds() -> Vec<&'static str> {
    let mut kinds = history_kinds();
    kinds.push("session/update");
    kinds
}

/// One record from two input bytes: `op` picks the kind and shape, `arg` its numbers.
fn record(seq: u64, op: u8, arg: u8) -> EventRecord {
    let kinds = kinds();
    // Half the records are prompts or turn ends, so turns open and close often.
    let kind = match op % 8 {
        0..=1 => "user_message",
        2 => "turn_result",
        3 => ["turn_end", "turn_error"][usize::from(arg & 1)],
        _ => kinds[usize::from(arg) % kinds.len()],
    };
    let dir = ["mux", "in", "out"][usize::from(op >> 3) % 3];
    let mut msg = serde_json::Map::new();
    msg.insert(
        "text".into(),
        json!(format!("prompt {seq} {}", "w".repeat(usize::from(arg % 4) * 50))),
    );
    if op & 0x40 != 0 {
        msg.insert("steer".into(), json!(true));
    }
    if arg & 2 != 0 {
        msg.insert("turnId".into(), json!(format!("t-{seq}")));
    }
    match arg >> 5 {
        0 => {}
        1 => {
            msg.insert("status".into(), json!("failed"));
        }
        2 => {
            msg.insert("status".into(), json!("completed"));
            msg.insert("stopReason".into(), json!("end_turn"));
        }
        3 => {
            msg.insert("error".into(), json!({"message": "boom"}));
            msg.insert("detail".into(), json!("outcome_unknown"));
        }
        4 => {
            msg.insert("params".into(), json!({"update": {"used": u64::from(arg) * 1000}}));
        }
        5 => {
            msg.insert("id".into(), json!(seq));
            msg.insert("response".into(), json!({"request_id": format!("init-{seq}")}));
        }
        6 => {
            msg.insert("status".into(), json!("running"));
            msg.insert("command".into(), json!("c"));
        }
        _ => {
            msg.insert("startedAt".into(), json!(seq * 10));
            msg.insert("endedAt".into(), json!(seq * 10 + 5));
        }
    }
    EventRecord {
        seq,
        at: 1_000 + seq * 10 + u64::from(arg % 7),
        dir: dir.into(),
        kind: kind.into(),
        msg: Value::Object(msg),
        host_seq: None,
    }
}

/// The property on a sequence of steps decoded from `input`: byte 0 the ring cap (1..=8, for
/// `KEEP_TURNS`), then two bytes a step. A step's first byte below 0xC0 is a record; 0xC0..=0xEF
/// a read for `limit = arg % 24` (0 included); 0xF0.. drops the chat's fold (a compaction or
/// journal restore: `Hub::forget_history_fold`), so the next read folds from the log's start.
/// Every input decodes; none is rejected.
pub fn check_history_input(input: &[u8]) {
    let Some((&cap, steps)) = input.split_first() else { return };
    let keep = 1 + usize::from(cap % 8);
    let mut log: Vec<EventRecord> = Vec::new();
    // The chat's fold and the old one, and the log index each has folded through.
    let (mut ring, mut ring_through) = (HistoryFold::default(), 0usize);
    let (mut old, mut old_through) = (OldFold::new(), 0usize);
    for step in steps.chunks(2) {
        let (op, arg) = (step[0], step.get(1).copied().unwrap_or(0));
        match op {
            0..0xC0 => {
                let seq = log.len() as u64 + 1;
                log.push(record(seq, op, arg));
            }
            0xC0..0xF0 => {
                check_read(
                    &log,
                    keep,
                    usize::from(arg % 24),
                    &mut ring,
                    &mut ring_through,
                    &mut old,
                    &mut old_through,
                );
            }
            _ => {
                (ring, ring_through) = (HistoryFold::default(), 0);
                (old, old_through) = (OldFold::new(), 0);
            }
        }
    }
    // A final read at a limit past the cap (the whole-log fallback) and one within it.
    for limit in [keep + 3, 1] {
        check_read(&log, keep, limit, &mut ring, &mut ring_through, &mut old, &mut old_through);
    }
}

/// One read for `limit` turns, as `Hub::history_folded` answers it: the fold catches up on the
/// records logged since its last read, then answers, or the whole log answers when it is short.
fn check_read(
    log: &[EventRecord],
    keep: usize,
    limit: usize,
    ring: &mut HistoryFold,
    ring_through: &mut usize,
    old: &mut OldFold,
    old_through: &mut usize,
) {
    for e in &log[*ring_through..] {
        ring.apply_bounded(e.clone(), keep);
        assert!(
            ring.turns.len() <= keep,
            "the ring holds {} turns past its cap {keep}",
            ring.turns.len()
        );
    }
    *ring_through = log.len();
    for e in &log[*old_through..] {
        old.apply(e.clone(), keep);
    }
    *old_through = log.len();

    let want = history_turns_old(limit, log);
    let fast = ring.held(limit).unwrap_or_else(|| history_turns(limit, log.iter().cloned()));
    let before = old.held(limit).unwrap_or_else(|| history_turns_old(limit, log));
    assert_eq!(
        fast, want,
        "the ring's read (cap {keep}, limit {limit}) != every turn's newest {limit}"
    );
    assert_eq!(
        before, want,
        "the pre-#84131 read (cap {keep}, limit {limit}) != every turn's newest"
    );
    assert_eq!(history_turns(limit, log.iter().cloned()), want, "history_turns (limit {limit})");
    // `newest` itself, wherever the ring holds what it is asked for.
    let held = ring.turns.len() + usize::from(ring.cur.is_some());
    if !ring.dropped || limit <= held {
        assert_eq!(ring.newest(limit), want, "newest({limit}) on a ring of cap {keep}");
    }
}

/// The worst-case bench's timed body: `turns` turns of four records folded and the newest `limit`
/// read once at the end, by the ring (`history_turns`) or the pre-#84131 fold.
pub fn bench_history(turns: u64, limit: usize, fast: bool) -> usize {
    let records = (0..turns).flat_map(|t| {
        let first = t * 4 + 1;
        [
            record(first, 0, 0),
            record(first + 1, 4, 3),
            record(first + 2, 4, 0x80),
            record(first + 3, 2, 0x42),
        ]
    });
    if fast {
        history_turns(limit, records).len()
    } else {
        let records: Vec<EventRecord> = records.collect();
        history_turns_old(limit, &records).len()
    }
}

#[cfg(all(test, acpmux_tests_hub))]
mod tests {
    use super::*;
    use proptest::prelude::*;

    /// Every crash the fuzz target or the scheduled fleet job found, replayed through the property.
    #[test]
    fn fuzz_regressions_history_fold_replay() {
        let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("tests/fuzz_regressions/history_fold");
        let Ok(entries) = std::fs::read_dir(&dir) else { return };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_file() && !path.file_name().unwrap().to_string_lossy().starts_with('.') {
                let input = std::fs::read(&path).unwrap();
                let run = std::panic::catch_unwind(|| check_history_input(&input));
                assert!(run.is_ok(), "fuzz regression {} fails again", path.display());
            }
        }
    }

    /// Long histories against small caps: the ring wraps many times, reads land before and after
    /// each wrap, with and without an open turn, and across fold resets.
    #[test]
    fn long_history_small_cap_wraps_and_matches_every_turn() {
        for cap in 0u8..8 {
            let mut input = vec![cap];
            for t in 0u8..200 {
                input.extend_from_slice(&[0, t]); // a prompt
                input.extend_from_slice(&[4, t]); // something the timing or summary reads
                if t % 3 != 0 {
                    input.extend_from_slice(&[2, t]); // its result
                }
                input.extend_from_slice(&[0xC0, t % 24]); // a read
                if t % 50 == 49 {
                    input.extend_from_slice(&[0xF0, 0]); // the fold dropped
                }
            }
            check_history_input(&input);
        }
    }

    proptest! {
        #[test]
        fn ring_reads_match_the_old_fold_and_every_turn(input in proptest::collection::vec(any::<u8>(), 0..600)) {
            check_history_input(&input);
        }

        /// Mostly records with reads sprinkled in: longer histories than uniform bytes give.
        #[test]
        fn ring_reads_match_on_record_heavy_logs(
            cap in any::<u8>(),
            steps in proptest::collection::vec((0u8..0xC0, any::<u8>(), 0u8..10), 0..400),
        ) {
            let mut input = vec![cap];
            for (op, arg, read) in steps {
                input.extend_from_slice(&[op, arg]);
                if read == 0 {
                    input.extend_from_slice(&[0xC0, arg]);
                }
            }
            check_history_input(&input);
        }
    }
}
