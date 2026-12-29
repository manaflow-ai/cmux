use super::*;

/// A log load reads its open segment back for turn results (`Hub::catch_up_locked`), then
/// scans it strictly for its ownership epoch and transfer authority. A read back that copied the
/// segment by heads left a copy no strict scan takes, so each of them read the whole open segment
/// again: a 20 MB chat's restart read 2.7x a 2 MB one's bytes (`stress::god_chat`, CI run
/// 46117643851). The checked read back makes the copy by every line, and the strict scans
/// read it, not the segment.
#[test]
fn a_checked_read_back_makes_the_copy_a_strict_scan_takes() {
    if !cfg!(target_os = "linux") {
        return; // A thread's reads are counted on Linux only.
    }
    for checked in [false, true] {
        let root = root();
        // One segment, being written: no rotation copied it.
        let store = LocalStore::new(root.clone(), 64 << 20).unwrap();
        let mut seq = 0;
        for _ in 0..40 {
            for kind in
                ["turn_result"].into_iter().chain(std::iter::repeat_n("tool_call_update", 200))
            {
                seq += 1;
                store.append("c", &rec(seq, kind)).unwrap();
            }
        }
        store.flush().unwrap();
        let segments = store.segments("c").unwrap();
        assert_eq!(segments.len(), 1);
        let _ = std::fs::remove_dir_all(root.join("c").join(DIR));
        let open = std::fs::metadata(&segments[0].1).unwrap().len();
        assert!(open >= 2 * COPY_AFTER, "{open} bytes");
        let skip = |_: &[u8], kind: &[u8]| kind != b"turn_result";
        let mut results = 0;
        let mut visit = |_| {
            results += 1;
            results < 8
        };
        let before = read_bytes();
        if checked {
            store.scan_back_checked("c", 0, u64::MAX, &skip, &mut visit).unwrap();
        } else {
            store.scan_back_indexed("c", 0, u64::MAX, &skip, &mut visit).unwrap();
        }
        let mut found = 0;
        for _ in 0..2 {
            store
                .scan_kinds_after_strict("c", 0, &["turn_result"], &mut |_| {
                    found += 1;
                    true
                })
                .unwrap();
        }
        let read = read_bytes() - before;
        assert_eq!(found, 80);
        eprintln!("checked {checked}: a read back and two strict scans read {read} of {open}");
        if checked {
            assert!(read < open + open / 4, "checked: read {read} bytes of a {open}-byte segment");
        } else {
            assert!(read > open + open / 2, "by heads: read {read} bytes of a {open}-byte segment");
        }
        let _ = std::fs::remove_dir_all(&root);
    }
}

/// Bytes this thread has read (Linux `rchar`): other tests' reads are not counted.
fn read_bytes() -> u64 {
    std::fs::read_to_string("/proc/thread-self/io")
        .ok()
        .and_then(|io| {
            io.lines().find(|l| l.starts_with("rchar:"))?.split_whitespace().nth(1)?.parse().ok()
        })
        .unwrap_or(0)
}

/// A scan for the indexed kinds past `after` (a restore point's seq, `hub/restore_point.rs`)
/// reads the copies of the segments from the one that holds `after + 1` on, not every copy: each
/// fold of a restored chat's log load (its transfer authority, its open turn, its queue, its
/// message copies) read every segment's copy from the log's first, so a load from a restore point
/// still cost the chat's whole history in opens and copies (infinite chats, Leo 2026-11-19).
#[test]
fn a_kind_scan_past_a_seq_reads_only_the_copies_past_it() {
    if !cfg!(target_os = "linux") {
        return; // A thread's reads are counted on Linux only.
    }
    let root = root();
    let (store, log) = store_with_log(&root, 200);
    let kinds = ["queued", "turn_started", "turn_result"];
    // The copies, as a log load makes them.
    let all = scanned(&store, &kinds);
    let segments = store.segments("c").unwrap().len();
    assert!(segments > 40, "{segments} segments");
    let whole = read_bytes();
    assert_eq!(scanned(&store, &kinds), all);
    let whole = read_bytes() - whole;
    let after = log[log.len() - 48].seq;
    let expected: Vec<EventRecord> = all.iter().filter(|r| r.seq > after).cloned().collect();
    for strict in [false, true] {
        let mut got = Vec::new();
        let tail = read_bytes();
        let mut visit = |r: EventRecord| {
            got.push(r);
            true
        };
        if strict {
            store.scan_kinds_after_strict("c", after, &kinds, &mut visit).unwrap();
        } else {
            store.scan_kinds_after("c", after, &kinds, &mut visit).unwrap();
        }
        let tail = read_bytes() - tail;
        eprintln!(
            "kind scan past {after} (strict {strict}): read {tail} bytes; whole scan {whole}"
        );
        assert_eq!(got, expected, "strict: {strict}");
        assert!(
            tail * 10 < whole,
            "strict {strict}: past {after} read {tail} bytes, the whole {whole}"
        );
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// A scan past `after` (a log load past its restore point) reads no segment before the one that
/// holds `after + 1`, neither its copy nor its bytes: a strict one past a damaged first segment
/// reads, where one of the whole log fails, and both return exactly the records past `after`
/// (goal infinite-chats: a 514 MB chat's restart read every segment's copy from the start).
#[test]
fn a_scan_past_a_seq_reads_no_segment_before_it() {
    let root = root();
    let (store, log) = store_with_log(&root, 12);
    let segments = store.segments("c").unwrap();
    assert!(segments.len() > 4, "the log spans many segments: {}", segments.len());
    let (_, first) = segments[0].clone();
    // The first record of the third segment: everything before it is at or before `after`.
    let third = crate::store::log_line::first_seq(&segments[2].1).unwrap().unwrap();
    let after = third - 1;
    let mut file = std::fs::OpenOptions::new().append(true).open(&first).unwrap();
    file.write_all(b"{\"seq\": not json}\n").unwrap();
    drop(file);
    let kinds = ["queued", "turn_result"];
    let past: Vec<EventRecord> =
        log.iter().filter(|r| r.seq > after && kinds.contains(&r.kind.as_str())).cloned().collect();
    let read_past = |strict: bool| {
        let mut out = Vec::new();
        let mut visit = |r: EventRecord| {
            out.push(r);
            true
        };
        let result = if strict {
            store.scan_kinds_after_strict("c", after, &kinds, &mut visit)
        } else {
            store.scan_kinds_after("c", after, &kinds, &mut visit)
        };
        result.map(|()| out)
    };
    assert!(
        store.scan_kinds_after_strict("c", 0, &kinds, &mut |_| true).is_err(),
        "a strict scan of the whole log reads the damaged first segment"
    );
    assert_eq!(read_past(true).unwrap(), past, "strict, past the damaged segment");
    assert_eq!(read_past(false).unwrap(), past, "lenient");
    assert_eq!(read_past(true).unwrap(), past, "strict again, from the copies");
    let _ = std::fs::remove_dir_all(&root);
}

/// A segment copied to another file (a staged prefix moved across file systems) takes the copy
/// its source had, carried (`carry_copy`): a scan of the copied segment reads that copy, not the
/// segment, and a copy carried onto a file with other bytes than it covers is not taken.
#[test]
fn a_copy_carried_to_a_copied_segment_is_read_and_one_of_other_bytes_is_not() {
    let (from_root, to_root) = (root(), root());
    let (store, log) = store_with_log(&from_root, 12);
    let kinds = ["queued", "turn_started", "turn_result"];
    let expected: Vec<EventRecord> =
        log.iter().filter(|r| kinds.contains(&r.kind.as_str())).cloned().collect();
    assert_eq!(scanned(&store, &kinds), expected);
    let to = LocalStore::new(to_root.clone(), 4096).unwrap();
    let (events, copies) =
        (to_root.join("c").join("events"), to_root.join("c").join(kind_index::DIR));
    crate::config::private_state_dir(&events).unwrap();
    crate::config::private_state_dir(&copies).unwrap();
    for (index, path) in store.segments("c").unwrap() {
        let name = format!("{index:06}.ndjson");
        std::fs::copy(&path, events.join(&name)).unwrap();
        let carried = carry_copy(
            &from_root.join("c").join(kind_index::DIR).join(&name),
            &events.join(&name),
            &copies.join(&name),
        )
        .unwrap();
        assert!(carried, "segment {index}");
        // Only the copy holds the records now: the copied segment's bytes are blanked.
        let len = std::fs::metadata(events.join(&name)).unwrap().len();
        std::fs::OpenOptions::new()
            .write(true)
            .open(events.join(&name))
            .unwrap()
            .write_all(" ".repeat(len as usize).as_bytes())
            .unwrap();
    }
    assert_eq!(scanned(&to, &kinds), expected, "the carried copies hold every record");
    // Carried onto a shorter file than it covers: not taken.
    let (first, _) = store.segments("c").unwrap()[0].clone();
    let name = format!("{first:06}.ndjson");
    std::fs::write(events.join(&name), b"").unwrap();
    let short = carry_copy(
        &from_root.join("c").join(kind_index::DIR).join(&name),
        &events.join(&name),
        &copies.join(&name),
    )
    .unwrap();
    assert!(!short, "a copy of more bytes than the file holds is not carried");
    let _ = std::fs::remove_dir_all(&from_root);
    let _ = std::fs::remove_dir_all(&to_root);
}

/// A chat never scanned (new, seeded, moved in) has a copy of every segment its appends filled,
/// made at rotation (`store/segment_writer.rs`) and saying all its lines read: its first strict
/// scan reads the copies and the open segment, not the history (a 1 GB chat read 1.18 GB).
#[test]
fn a_chat_never_scanned_has_a_copy_of_every_filled_segment() {
    let root = root();
    let (store, log) = store_with_log(&root, 40);
    let segments = store.segments("c").unwrap();
    assert!(segments.len() > 8, "{} segments", segments.len());
    let (open, filled) = segments.split_last().unwrap();
    for (index, path) in filled {
        let stamp = kind_index::Stamp::of(&std::fs::File::open(path).unwrap()).unwrap();
        if stamp.id.2 == 0 {
            return; // No birth time on this file system: no copies kept.
        }
        let copy = store.read_kind_index("c", *index, &stamp).expect("a copy");
        assert!(copy.len == stamp.len && copy.parsed, "segment {index}: a whole, parsed copy");
    }
    assert!(!root.join("c").join(DIR).join(format!("{:06}.ndjson", open.0)).exists());
    let kinds = ["queued", "turn_result"];
    let expected: Vec<EventRecord> =
        log.iter().filter(|r| kinds.contains(&r.kind.as_str())).cloned().collect();
    let log_bytes: u64 = segments.iter().map(|(_, p)| std::fs::metadata(p).unwrap().len()).sum();
    let before = read_bytes();
    let mut got = Vec::new();
    store
        .scan_kinds_strict("c", &kinds, &mut |r| {
            got.push(r);
            true
        })
        .unwrap();
    let read = read_bytes() - before;
    assert_eq!(got, expected);
    if cfg!(target_os = "linux") {
        assert!(read * 2 < log_bytes, "the first strict scan read {read} of {log_bytes} bytes");
    }
    let _ = std::fs::remove_dir_all(&root);
}

/// Prompt-id lookups of a chat the size of Leo's busiest while it is written to, counted and
/// timed (one harness, before and after): `cargo test --release -p acpmux --lib
/// kind_index_lookup_bench -- --ignored --nocapture`. One chat of `ACPMUX_KIND_BENCH_TURNS` turns
/// (default 12,000: about 330,000 lines, 200,000 of them indexed, in some 600 segments of 256
/// KiB, as his chat of 221,388 indexed lines in 771 segments), its copies made, then read by a
/// new store per leg as a daemon start reads them. Each lookup follows a turn appended to the chat:
/// `resend`, a resend's two keyed scans ([`resend_reads`], `prompt_with`'s
/// `logged_inbox_answer` and `logged_prompt_records`); `resend_past_budget`, the same with the
/// held heads' budget at 1 MiB, so the scans read the copies the heads lost (a chat past
/// `kind_heads::BUDGET`, or many chats at once); `indexed`, an inbox scan of one prompt's
/// records through every copy (`scan_kinds`). Per lookup: the bytes `fnv_on` hashed, the copies'
/// bytes read, the thread's bytes read (Linux `rchar`), and wall time (cmux NEXT NIGHTLY
/// f3b932edb979, 2026-11-23: `read_kind_index` → `fnv_on` led a daemon at 112% of a core).
#[cfg(unix)]
#[test]
#[ignore = "a timing harness, run by hand"]
fn kind_index_lookup_bench() {
    let env = |name: &str, default: u64| {
        std::env::var(name).ok().and_then(|v| v.parse().ok()).unwrap_or(default)
    };
    let turns = env("ACPMUX_KIND_BENCH_TURNS", 12_000);
    let lookups = env("ACPMUX_KIND_BENCH_LOOKUPS", 40);
    let segment_bytes = 256 << 10;
    let root = root();
    let mut seq = 0;
    {
        let store = LocalStore::new(root.clone(), segment_bytes).unwrap();
        let mut log = Vec::new();
        for turn in 0..turns {
            append_busy_turn(&store, "coord", &mut seq, turn, &mut log);
            log.clear();
        }
        store.flush().unwrap();
        // The copies made, as a running daemon's log loads made them.
        store.scan_kinds("coord", INDEXED_KINDS, &mut |_| true).unwrap();
    }
    let segments =
        LocalStore::new(root.clone(), segment_bytes).unwrap().segments("coord").unwrap().len();
    let copy_bytes: u64 = std::fs::read_dir(root.join("coord").join(DIR))
        .unwrap()
        .map(|e| e.unwrap().metadata().unwrap().len())
        .sum();
    let indexed = |store: &LocalStore, prompt: &str| {
        let mut seen = 0u64;
        store
            .scan_kinds("coord", &["inbox", "inbox_answered"], &mut |r| {
                seen += u64::from(r.msg["promptId"] == prompt);
                true
            })
            .unwrap();
        seen
    };
    let mut turn = turns;
    for label in ["resend", "resend_past_budget", "indexed"] {
        // A store of its own, as a daemon start: nothing held of an earlier leg.
        let store = LocalStore::new(root.clone(), segment_bytes).unwrap();
        let resend = label.starts_with("resend");
        kind_heads::BUDGET_FOR.with(|b| b.set((label == "resend_past_budget").then_some(1 << 20)));
        // The first lookup after a start hashes every copy it reads once.
        let warm = busy_id('m', 0);
        if resend {
            resend_reads(&store, "coord", &warm);
        } else {
            indexed(&store, &warm);
        }
        kind_index::HASHED.with(|n| n.set(0));
        kind_index::COPY_BYTES.with(|n| n.set(0));
        let (mut wall, read0) = (std::time::Duration::ZERO, thread_read_bytes());
        for call in 0..lookups {
            let mut log = Vec::new();
            append_busy_turn(&store, "coord", &mut seq, turn, &mut log);
            turn += 1;
            store.flush().unwrap();
            let asked = (call * 7919) % turns;
            let started = std::time::Instant::now();
            let found = if resend {
                resend_reads(&store, "coord", &busy_id('p', asked))
            } else {
                indexed(&store, &busy_id('m', asked - asked % 3))
            };
            wall += started.elapsed();
            assert!(found > 0, "{label}: lookup {call} found nothing");
        }
        let per = |n: u64| n as f64 / lookups as f64;
        println!(
            "KIND_INDEX_BENCH {label} turns={turns} lines={seq} segments={segments} \
             copy_mib={:.1} lookups={lookups} hashed_kib_per_lookup={:.1} \
             copy_read_kib_per_lookup={:.1} thread_read_kib_per_lookup={:.1} \
             wall_ms_per_lookup={:.2}",
            copy_bytes as f64 / f64::from(1 << 20),
            per(kind_index::HASHED.with(std::cell::Cell::get)) / 1024.0,
            per(kind_index::COPY_BYTES.with(std::cell::Cell::get)) / 1024.0,
            per(thread_read_bytes() - read0) / 1024.0,
            wall.as_secs_f64() * 1e3 / lookups as f64,
        );
    }
    kind_heads::BUDGET_FOR.with(|b| b.set(None));
    let _ = std::fs::remove_dir_all(&root);
}

/// A page of prompts from a sealed segment whose copy the last page checked reads that copy by
/// window, as far as the page goes, not whole: each page read and split its segment's whole copy,
/// so `promptPageUs` rose 1.37x from 1 MB of chat to 100 MB and 1 GB (`chat_size_sweep`, goal
/// infinite-chats, found by goal-infinite-chats-a-2). The window's page is the whole read's.
#[test]
fn a_second_prompt_page_reads_a_checked_copy_by_window() {
    let root = root();
    let store = LocalStore::new(root.clone(), 1 << 20).unwrap();
    for seq in 1..=2_400 {
        let kind = if seq % 2 == 0 { "user_message" } else { "turn_started" };
        store.append("c", &rec(seq, kind)).unwrap();
    }
    store.flush().unwrap();
    let segments = store.segments("c").unwrap();
    assert!(segments.len() >= 3, "{} segments", segments.len());
    // The page starts before the newest segment, whose copy the appends have not made.
    let (_, newest) = segments.last().unwrap();
    let before = super::super::log_line::first_seq(newest).unwrap().unwrap();
    let page = |store: &LocalStore| {
        let mut prompts = Vec::new();
        store
            .scan_back_indexed("c", 0, before, &|_, kind| kind != b"user_message", &mut |r| {
                if r.kind == "user_message" {
                    prompts.push(r.seq);
                }
                prompts.len() < 16
            })
            .unwrap();
        prompts
    };
    let first = page(&store);
    assert_eq!(first.len(), 16);
    let index = segments[segments.len() - 2].0;
    let copy_len = std::fs::metadata(store.kind_index_path("c", index)).unwrap().len();
    assert!(copy_len > 512 << 10, "a copy of {copy_len} bytes");
    kind_index::COPY_BYTES.with(|n| n.set(0));
    let again = page(&store);
    let read = kind_index::COPY_BYTES.with(std::cell::Cell::get);
    assert_eq!(again, first);
    assert!(read * 10 < copy_len, "the second page read {read} bytes of a {copy_len}-byte copy");
    // A store of its own checks nothing yet: it reads the copy whole, to the same page.
    let fresh = LocalStore::new(root.clone(), 1 << 20).unwrap();
    kind_index::COPY_BYTES.with(|n| n.set(0));
    assert_eq!(page(&fresh), first);
    assert!(kind_index::COPY_BYTES.with(std::cell::Cell::get) >= copy_len - 1024);
    let _ = std::fs::remove_dir_all(&root);
}

/// Detector for a scan that reads a copy's every line for the few it asked for (Leo's Mac,
/// 2026-11-30: the daemon at 78-111% of a core and 1.5 GB resident on a very long chat, each
/// `turn_result` lookup, withdrawn prompt check and inbox page reading every `user_message` and
/// `process_update` line the chat ever wrote into one buffer). A scan of a copy this store has
/// read before reads the lines of its kinds alone, and finds the same records as a store of its own.
#[test]
fn a_scan_of_a_placed_copy_reads_only_the_lines_of_its_kinds() {
    let root = root();
    let store = LocalStore::new(root.clone(), 1 << 30).unwrap();
    let mut log = Vec::new();
    let mut seq = 0;
    let mut grow = |log: &mut Vec<EventRecord>, n: u64| {
        for _ in 0..n {
            seq += 1;
            // Few turn results among many prompts: the lines a lookup wants are a small share.
            let kind = if seq % 50 == 0 { "turn_result" } else { "user_message" };
            let r = rec(seq, kind);
            store.append("c", &r).unwrap();
            log.push(r);
        }
        store.flush().unwrap();
    };
    let of = |log: &[EventRecord], kinds: &[&str]| -> Vec<EventRecord> {
        log.iter().filter(|r| kinds.contains(&r.kind.as_str())).cloned().collect()
    };
    // Past COPY_AFTER: the first scan makes the copy and places its lines.
    grow(&mut log, 1_000);
    assert_eq!(scanned(&store, &["user_message", "turn_result"]), log);
    let index = store.segments("c").unwrap()[0].0;
    for round in 0..3 {
        let copy_len = std::fs::metadata(store.kind_index_path("c", index)).unwrap().len();
        kind_index::COPY_BYTES.with(|n| n.set(0));
        assert_eq!(scanned(&store, &["turn_result"]), of(&log, &["turn_result"]), "round {round}");
        let read = kind_index::COPY_BYTES.with(std::cell::Cell::get);
        assert!(read * 10 < copy_len, "round {round}: read {read} bytes of a {copy_len}-byte copy");
        // Grown past COPY_AFTER again: the scan adds to the copy and places the new lines too.
        grow(&mut log, 1_000);
        assert_eq!(scanned(&store, &["user_message", "turn_result"]), log, "round {round}");
        assert_eq!(scanned(&store, &["user_message"]), of(&log, &["user_message"]));
    }
    // A store of its own reads the copies whole, to the same records.
    let fresh = LocalStore::new(root.clone(), 1 << 30).unwrap();
    assert_eq!(scanned(&fresh, &["turn_result"]), of(&log, &["turn_result"]));
    assert!(store.kind_lines.held_bytes() > 0);
    store.delete("c").unwrap();
    assert_eq!(store.kind_lines.held_bytes(), 0, "a deleted chat's places are dropped");
    let _ = std::fs::remove_dir_all(&root);
}

/// A copy changed on disk since its lines were placed (replaced, or cut) is not read by its old
/// places: the scan reads it whole, or past it, as a store of its own would.
#[test]
fn a_copy_changed_after_it_was_placed_is_read_whole() {
    let root = root();
    let (store, log) = store_with_log(&root, 40);
    let kinds = ["user_message", "turn_result"];
    let expected: Vec<EventRecord> =
        log.iter().filter(|r| kinds.contains(&r.kind.as_str())).cloned().collect();
    assert_eq!(scanned(&store, &kinds), expected);
    assert_eq!(scanned(&store, &kinds), expected);
    // Every copy replaced by one with its lines in another order and one dropped: same length.
    for (index, _) in store.segments("c").unwrap() {
        let path = store.kind_index_path("c", index);
        let Ok(bytes) = std::fs::read(&path) else { continue };
        let mut lines: Vec<&[u8]> = bytes.split_inclusive(|b| *b == b'\n').collect();
        if lines.len() < 3 {
            continue;
        }
        lines.swap(1, 2);
        let out: Vec<u8> = lines.concat();
        replace_file(&path, &out);
    }
    assert_eq!(scanned(&store, &kinds), expected);
    let _ = std::fs::remove_dir_all(&root);
}

fn replace_file(path: &Path, bytes: &[u8]) {
    let tmp = path.with_extension("tmp");
    std::fs::write(&tmp, bytes).unwrap();
    std::fs::rename(&tmp, path).unwrap();
}

/// A raw read back of kinds the chat's segments do not hold, `seq`s past `after` newest first.
fn back(store: &LocalStore, kinds: &[&str], after: u64) -> Vec<u64> {
    let mut out = Vec::new();
    let skip = |_: &[u8], kind: &[u8]| !kinds.iter().any(|k| k.as_bytes() == kind);
    Store::scan_back(store, "c", after, u64::MAX, &skip, &mut |r| {
        out.push(r.seq);
        true
    })
    .unwrap();
    out
}

fn want(log: &[EventRecord], kinds: &[&str], after: u64) -> Vec<u64> {
    log.iter()
        .rev()
        .filter(|r| r.seq > after && kinds.contains(&r.kind.as_str()))
        .map(|r| r.seq)
        .collect()
}

/// Detector for a page of a rare kind that walks every line of every segment on each ask (Leo's
/// daemon, 2026-11-30: a thread in `for_each_line_rev_between` under `scan_back_in` for a whole
/// sample). Once a read back walked a segment whole, the next passes it unread when it holds none
/// of the page's kinds; a segment appended to, or cut, is walked again; every page is as before.
#[cfg(unix)]
#[test]
fn a_read_back_of_kinds_a_segment_lacks_passes_it_once_walked() {
    use std::sync::atomic::Ordering::Relaxed;
    let root = root();
    let (store, mut log) = store_with_log(&root, 40);
    let segments = store.segments("c").unwrap().len() as u64;
    assert!(segments >= 20, "a log of many segments ({segments})");
    let passed = || store.segment_kinds.passed.load(Relaxed);
    for kinds in [&["plan"][..], &["turn_result"], &["queued", "turn_result"]] {
        for after in [0, 7, 300, 959] {
            assert_eq!(
                back(&store, kinds, after),
                want(&log, kinds, after),
                "{kinds:?} after {after}"
            );
        }
    }
    let before = passed();
    assert_eq!(back(&store, &["plan"], 0), Vec::<u64>::new());
    assert_eq!(passed() - before, segments, "a page of a kind no segment holds reads none");
    // An append changes the last segment: it is read again, the rest are passed.
    let seq = log.last().unwrap().seq + 1;
    let r = rec(seq, "plan");
    store.append("c", &r).unwrap();
    store.flush().unwrap();
    log.push(r);
    assert_eq!(back(&store, &["plan"], 0), vec![seq]);
    let before = passed();
    assert_eq!(back(&store, &["plan"], 0), vec![seq]);
    let now = store.segments("c").unwrap().len() as u64;
    assert_eq!(passed() - before, now - 1, "only the segment that holds it is read");
    // A sealed segment rewritten under its name (a compaction's rename) with a `plan` record in it.
    let (_, first) = store.segments("c").unwrap()[0].clone();
    let text = std::fs::read_to_string(&first).unwrap();
    let swapped = text.replacen("\"kind\":\"queued\"", "\"kind\":\"plan\"", 1);
    assert_ne!(text, swapped);
    let tmp = first.with_extension("swap");
    std::fs::write(&tmp, swapped.as_bytes()).unwrap();
    std::fs::rename(&tmp, &first).unwrap();
    let got = back(&store, &["plan"], 0);
    assert_eq!(got.len(), 2, "the rewritten segment's plan record is read: {got:?}");
    assert_eq!(got.first(), Some(&seq));
}
