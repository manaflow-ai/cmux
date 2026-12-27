//! A chat's pack sealed as its log grows (`hub/pack_as_it_grows.rs`).

use super::*;
use crate::store::{LocalStore, META_SCHEMA, SessionMeta};
use std::time::{Duration, Instant};

/// A log segment as the daemon rolls it (`config.rs`'s 8 MiB).
const LOG_SEGMENT: u64 = 8 << 20;

fn hub(sessions: &Path) -> Arc<Hub> {
    hub_with(sessions, LOG_SEGMENT)
}

fn hub_with(sessions: &Path, segment: u64) -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    Hub::new(cfg, Box::new(LocalStore::new(sessions.to_owned(), segment).unwrap()))
}

fn chat(hub: &Hub, id: &str) -> Arc<Session> {
    let meta: SessionMeta = serde_json::from_value(json!({
        "schema": META_SCHEMA, "id": id, "name": id, "harness": "fake", "cwd": "/w",
        "status": "idle", "createdAt": 1, "updatedAt": 1,
    }))
    .unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(id.to_owned(), session.clone());
    session
}

/// About 2.2 KiB of agent text a record, little of it repeated, so zstd has real work.
struct Text(u64);

impl Text {
    fn next(&mut self) -> String {
        let mut words = String::with_capacity(2300);
        while words.len() < 2200 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            let len = 2 + (self.0 % 9) as usize;
            words.extend((0..len).map(|i| char::from(b'a' + ((self.0 >> (i * 5)) % 26) as u8)));
            words.push(' ');
        }
        words
    }
}

/// Appends records through the hub until the chat's log holds `bytes`; each append's time.
fn grow(
    hub: &Hub,
    session: &Session,
    sessions: &Path,
    bytes: u64,
    text: &mut Text,
) -> Vec<Duration> {
    let mut times = Vec::new();
    let mut n = 0u64;
    while !n.is_multiple_of(256) || log_bytes(sessions, &session.id) < bytes {
        let msg = json!({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": session.id, "update": {"sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": text.next()}}}});
        let started = Instant::now();
        hub.append(session, "in", "agent_message_chunk", msg);
        times.push(started.elapsed());
        n += 1;
    }
    times
}

fn log_bytes(sessions: &Path, id: &str) -> u64 {
    std::fs::read_dir(sessions.join(id).join("events"))
        .map(|rd| {
            rd.flatten()
                .filter(|e| e.file_name().to_string_lossy().ends_with(".ndjson"))
                .map(|e| e.metadata().map(|m| m.len()).unwrap_or(0))
                .sum()
        })
        .unwrap_or(0)
}

fn manifest(hub: &Hub, id: &str) -> Option<pack::Manifest> {
    pack::Manifest::load(&hub.pack_store(id).unwrap(), id).unwrap()
}

fn sealed(m: &Option<pack::Manifest>) -> usize {
    m.as_ref().map_or(0, |m| m.segments.iter().filter(|s| s.sealed).count())
}

/// Waits up to a minute for the chat's pack to hold `want` sealed segments.
async fn sealed_by_worker(hub: &Hub, id: &str, want: usize) -> pack::Manifest {
    let started = Instant::now();
    loop {
        let m = manifest(hub, id);
        if sealed(&m) >= want {
            return m.unwrap();
        }
        assert!(started.elapsed() < Duration::from_secs(60), "{} sealed of {want}", sealed(&m));
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// The chat's lines as an export writes them, through its last seq.
fn export_lines(hub: &Hub, session: &Session, dir: &Path) -> Vec<u8> {
    let path = dir.join("export.ndjson");
    let through = session.read_meta(|m| m.last_seq);
    let (last, _) = hub.write_lines(session, 0, through, &path).unwrap();
    assert_eq!(last, through);
    std::fs::read(path).unwrap()
}

fn pct(times: &mut [Duration], p: f64) -> Duration {
    times.sort();
    times[((times.len() as f64 - 1.0) * p).round() as usize]
}

/// A log grown past two 4 MiB marks has its pack sealed with nobody asking for one, and no
/// append waits for it: while the seal cannot run (its chat's pack turn is held) every append
/// still lands. Past a third mark the seal extends the pack from its sealed end, reading only
/// the new records; the pack then reads back byte for byte as the export's lines, is the pack a
/// whole pack of them makes, and a move's pack after it keeps every sealed segment.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_growing_log_has_its_pack_sealed_unasked_and_no_append_waits_for_it() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(&sessions);
    let id = "pack-grows-a";
    let session = chat(&hub, id);
    let worker = hub.pack_as_it_grows_worker().expect("on by default");
    let mut text = Text(0x9e37_79b9_7f4a_7c15);

    // (c) The seal cannot run, and the log passes two marks anyway.
    let held = PackTurn::take(id);
    let times = grow(&hub, &session, &sessions, (8 << 20) + (1 << 20), &mut text);
    assert_eq!(sealed(&manifest(&hub, id)), 0, "nothing sealed while the turn is held");
    let slowest = times.iter().max().unwrap();
    assert!(*slowest < Duration::from_secs(2), "an append took {slowest:?}");
    drop(held);

    // (a) The manifest lists both sealed segments: nobody asked for a pack.
    let first = sealed_by_worker(&hub, id, 2).await;
    assert!(first.segments.iter().take(2).all(|s| s.raw >= 4 << 20));

    // Past a third mark: extended from the sealed end. The turn is held across the growth, as
    // in (c): the mark's seal runs once every record is stored. Unheld, it can run at the mark
    // itself, packing only the records stored by then (the module docs: "one whose append is
    // under way waits for the next seal"), and its third segment fills only at the next mark,
    // 4 MiB on, which this log never reaches ("2 sealed of 3" under CI load).
    let held = PackTurn::take(id);
    grow(&hub, &session, &sessions, (12 << 20) + (1 << 20), &mut text);
    assert_eq!(sealed(&manifest(&hub, id)), 2, "nothing more sealed while the turn is held");
    drop(held);
    sealed_by_worker(&hub, id, 3).await;
    // Once more by hand, so the pack covers every record appended.
    let last = hub.seal_pack(id).unwrap().unwrap();
    assert!(last.extended, "a seal after the first reads only what follows the sealed end");
    assert!(last.stats.encoded_bytes < 8 << 20, "{:?}", last.stats);

    // (b) Byte for byte the export's lines, and the same pack a whole pack of them makes.
    let want = export_lines(&hub, &session, root.path());
    let store = hub.pack_store(id).unwrap();
    let mut back = Vec::new();
    pack::Pack::open(&store, id).unwrap().cat(&mut back).unwrap();
    assert_eq!(back.len(), want.len());
    assert!(back == want, "the pack does not read back as the export's lines");
    let fresh = pack::Store::new(root.path().join("fresh"));
    let file = root.path().join("export.ndjson");
    let (whole, _) = pack::pack(&fresh, id, &[file], &pack::Params::default(), true).unwrap();
    assert_eq!(last.manifest, whole, "the grown pack is the whole pack of the export's lines");

    // A move's pack keeps every sealed segment and encodes only the open one.
    let through = session.read_meta(|m| m.last_seq);
    let work = root.path().join("move");
    let (_, stats, _) = hub.pack_through(&session, through, &store, &work).unwrap();
    assert_eq!(stats.kept_segments as usize, sealed(&Some(whole)), "{stats:?}");

    hub.shutdown_all().await;
    tokio::time::timeout(Duration::from_secs(10), worker)
        .await
        .expect("the worker ends at shutdown")
        .unwrap();
}

/// A log whose lines were rewritten (its stamp went up) is packed whole again, never extended
/// from segments that may no longer be its lines.
#[test]
fn a_rewritten_log_is_packed_whole_again() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(&sessions);
    let id = "pack-grows-b";
    let session = chat(&hub, id);
    let mut text = Text(7);
    grow(&hub, &session, &sessions, (4 << 20) + (1 << 20), &mut text);
    assert!(!hub.seal_pack(id).unwrap().unwrap().extended, "a daemon's first seal is whole");
    grow(&hub, &session, &sessions, (8 << 20) + (1 << 20), &mut text);
    assert!(hub.seal_pack(id).unwrap().unwrap().extended);
    hub.store.bump_log_stamp(id, 1).unwrap();
    grow(&hub, &session, &sessions, (9 << 20) + (512 << 10), &mut text);
    let again = hub.seal_pack(id).unwrap().unwrap();
    assert!(!again.extended, "a rewritten log is packed whole");
    assert_eq!(again.stats.kept_segments, 2, "{:?}", again.stats);
}

/// A seal that failed is not trusted: the next one packs whole and re-verifies, it does not try
/// the same extension again.
#[test]
fn a_failed_seal_is_followed_by_a_whole_pack() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(&sessions);
    let id = "pack-grows-c";
    let session = chat(&hub, id);
    let mut text = Text(11);
    grow(&hub, &session, &sessions, (4 << 20) + (1 << 20), &mut text);
    assert!(!hub.seal_pack(id).unwrap().unwrap().extended);
    grow(&hub, &session, &sessions, (8 << 20) + (1 << 20), &mut text);
    assert!(hub.seal_pack(id).unwrap().unwrap().extended);
    // The manifest cannot be read, so the extension fails.
    let path = hub.pack_store(id).unwrap().root().join("sessions").join(format!("{id}.json"));
    let good = std::fs::read(&path).unwrap();
    std::fs::write(&path, b"{ not a manifest").unwrap();
    grow(&hub, &session, &sessions, (9 << 20) + (512 << 10), &mut text);
    assert!(hub.seal_pack(id).is_err());
    assert_eq!(work_dirs(&hub, id), Vec::<String>::new(), "a failed seal leaves no scratch");
    assert!(!hub.pack_checked.lock().unwrap().contains_key(id), "a failed seal is forgotten");
    std::fs::write(&path, good).unwrap();
    let again = hub.seal_pack(id).unwrap().unwrap();
    assert!(!again.extended, "the seal after a failed one is whole");
    assert_eq!(again.stats.kept_segments, 2, "{:?}", again.stats);
}

/// Each seal encodes the open tail, and the next seal names new chunks in their place (a longer
/// tail, or a sealed segment). Nothing removed the tails a manifest stopped naming, so a chat's
/// `history-pack` grew by a tail per 4 MiB of log: a long coordinator chat's pack held about
/// twice what its manifest named, and its store stayed over its store budget. After every seal
/// the store holds only what the manifest names (past the sweep's grace, zero under test).
#[test]
fn seals_leave_no_chunk_the_manifest_does_not_name() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(&sessions);
    let id = "pack-grows-sweep";
    let session = chat(&hub, id);
    let mut text = Text(0x51_7cc1_b727_220a);
    for mib in [1u64, 2, 3, 5, 6, 7, 9, 10] {
        grow(&hub, &session, &sessions, mib << 20, &mut text);
        hub.seal_pack(id).unwrap().unwrap();
        let store = hub.pack_store(id).unwrap();
        let named: std::collections::BTreeSet<pack::Id> =
            manifest(&hub, id).unwrap().chunk_ids().unwrap().into_iter().collect();
        let held: std::collections::BTreeSet<pack::Id> = store.ids().unwrap().into_iter().collect();
        let unnamed = held.difference(&named).count();
        assert_eq!(unnamed, 0, "at {mib} MiB: {} chunks held, {} named", held.len(), named.len());
        assert!(named.is_subset(&held), "at {mib} MiB a named chunk is gone");
    }
    // Every record still reads back from the swept pack.
    let want = export_lines(&hub, &session, root.path());
    let mut back = Vec::new();
    pack::Pack::open(&hub.pack_store(id).unwrap(), id).unwrap().cat(&mut back).unwrap();
    assert!(back == want, "the swept pack does not read back as the export's lines");
}

/// The duress number (`--ignored`, prints): each append's time through the hub on a chat whose
/// log grows to 56 MB, with no pack worker and with it sealing every 4 MiB.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "a measurement: prints append p50/p99 with and without sealing"]
async fn append_latency_with_and_without_sealing() {
    const LOG: u64 = 56 << 20;
    let mut rows = Vec::new();
    for sealing in [false, true] {
        let root = tempfile::tempdir().unwrap();
        let sessions = root.path().join("sessions");
        let hub = hub(&sessions);
        let id = if sealing { "pack-duress-on" } else { "pack-duress-off" };
        let session = chat(&hub, id);
        let worker = sealing.then(|| hub.pack_as_it_grows_worker().unwrap());
        let mut text = Text(0x2545_f491_4f6c_dd1d);
        let started = Instant::now();
        let mut times = grow(&hub, &session, &sessions, LOG, &mut text);
        let wall = started.elapsed();
        let segments = if sealing {
            sealed_by_worker(&hub, id, (LOG / (4 << 20)) as usize - 1).await.segments.len()
        } else {
            0
        };
        rows.push(format!(
            "sealing={sealing} appends={} log={} MB wall={wall:?} p50={:?} p99={:?} p999={:?} max={:?} pack_segments={segments}",
            times.len(),
            log_bytes(&sessions, id) >> 20,
            pct(&mut times, 0.50),
            pct(&mut times, 0.99),
            pct(&mut times, 0.999),
            pct(&mut times, 1.0),
        ));
        hub.shutdown_all().await;
        if let Some(worker) = worker {
            let _ = tokio::time::timeout(Duration::from_secs(30), worker).await;
        }
    }
    for row in rows {
        println!("{row}");
    }
}

/// A chat that is purged is not packed, and what the hub remembered of its pack goes with it.
#[test]
fn a_purged_chat_is_not_packed_and_is_forgotten() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(&sessions);
    let id = "pack-grows-d";
    let session = chat(&hub, id);
    let mut text = Text(13);
    grow(&hub, &session, &sessions, (4 << 20) + (1 << 20), &mut text);
    assert!(hub.seal_pack(id).unwrap().is_some());
    assert!(hub.pack_checked.lock().unwrap().contains_key(id));
    session.purged.store(true, Ordering::SeqCst);
    assert!(hub.seal_pack(id).unwrap().is_none(), "a purged chat is not packed");
    assert!(!hub.pack_checked.lock().unwrap().contains_key(id), "and its entry is dropped");
    // A chat gone from the session map loses its entry too.
    hub.pack_checked.lock().unwrap().insert("no-such-chat".to_owned(), 1);
    assert!(hub.seal_pack("no-such-chat").unwrap().is_none());
    assert!(!hub.pack_checked.lock().unwrap().contains_key("no-such-chat"));
}

/// The `work-*` folders in chat `id`'s pack store.
fn work_dirs(hub: &Hub, id: &str) -> Vec<String> {
    let mut names: Vec<String> = std::fs::read_dir(hub.pack_store(id).unwrap().root())
        .unwrap()
        .flatten()
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with("work-"))
        .collect();
    names.sort();
    names
}

/// A seal that ends leaves no scratch in the chat's `history-pack`; one a daemon was killed in
/// (SIGKILL halfway through writing its lines, as a NIGHTLY's take-over or a crash does) is
/// removed by the next daemon's start, and by the chat's next seal, and so is a `work-<uuid>`
/// of a build that named them without a pid. Scratch of a daemon still running (this one) and
/// the pack itself stay. Leo's Mac held 24 GB of these in one chat (5 folders, 11-26 to 11-27).
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_interrupted_seals_scratch_is_removed_at_restart_and_a_finished_one_leaves_none() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(&sessions);
    let id = "pack-grows-scratch";
    let session = chat(&hub, id);
    let mut text = Text(13);
    grow(&hub, &session, &sessions, (4 << 20) + (1 << 20), &mut text);
    assert!(hub.seal_pack(id).unwrap().is_some());
    assert_eq!(work_dirs(&hub, id), Vec::<String>::new(), "a finished seal leaves no scratch");
    grow(&hub, &session, &sessions, (8 << 20) + (1 << 20), &mut text);
    assert!(hub.seal_pack(id).unwrap().unwrap().extended);
    assert_eq!(work_dirs(&hub, id), Vec::<String>::new(), "an extending seal leaves none");
    let packed = manifest(&hub, id).unwrap();

    let store = hub.pack_store(id).unwrap().root().to_owned();
    let killed_mid_seal = || {
        // A daemon killed with SIGKILL halfway through writing a seal's lines.
        let status = std::process::Command::new("sh")
            .arg("-c")
            .arg(r#"d="$1/work-$$-seal-x"; mkdir "$d"; head -c 1048576 /dev/zero > "$d/history.ndjson"; kill -9 $$"#)
            .arg("sh")
            .arg(&store)
            .status()
            .unwrap();
        assert!(!status.success());
    };
    killed_mid_seal();
    super::transfer_out::note_started();
    // A build before pids were in the names, long before this daemon began.
    let legacy = store.join("work-019ac1f2a3b47c5d8e9f0a1b2c3d4e5f");
    std::fs::create_dir(&legacy).unwrap();
    std::fs::write(legacy.join("history.ndjson"), vec![b'x'; 1 << 20]).unwrap();
    let long_ago = std::time::SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000);
    std::fs::File::open(&legacy).unwrap().set_modified(long_ago).unwrap();
    // One of this daemon (it runs), and one unowned but dated after this daemon began.
    let own = store.join(format!("work-{}-seal-live", std::process::id()));
    let fresh = store.join("work-019ac1f2a3b47c5d8e9f0a1b2c3d4e60");
    for d in [&own, &fresh] {
        std::fs::create_dir(d).unwrap();
    }
    let later = std::time::SystemTime::now() + Duration::from_secs(3600);
    std::fs::File::open(&fresh).unwrap().set_modified(later).unwrap();
    assert_eq!(work_dirs(&hub, id).len(), 4);

    // A daemon's start (`store_load.rs`) sweeps every chat's pack store.
    hub.sweep_all_pack_work();
    let want = vec![
        fresh.file_name().unwrap().to_string_lossy().into_owned(),
        own.file_name().unwrap().to_string_lossy().into_owned(),
    ];
    let started = Instant::now();
    while work_dirs(&hub, id) != want {
        assert!(started.elapsed() < Duration::from_secs(30), "left: {:?}", work_dirs(&hub, id));
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let kept = manifest(&hub, id).unwrap();
    assert_eq!(kept.segments.len(), packed.segments.len(), "the pack itself is kept");
    assert_eq!(kept.lines, packed.lines);

    // A daemon killed sealing while this one runs (a take-over's overlap): the chat's next
    // seal removes its scratch before writing its own, and leaves none of its own.
    killed_mid_seal();
    grow(&hub, &session, &sessions, (9 << 20) + (512 << 10), &mut text);
    assert!(hub.seal_pack(id).unwrap().is_some());
    assert_eq!(work_dirs(&hub, id), want);
    std::fs::remove_dir(&own).unwrap();
}

/// A whole pack of a log larger than a piece (`whole_piece`, 6 MiB in tests) runs in pieces,
/// each saving its sealed segments, and makes the same pack one pass over the export does;
/// it leaves no lines file behind.
#[test]
fn a_whole_pack_runs_in_pieces_and_is_the_one_pass_pack() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(&sessions);
    let id = "pack-grows-pieces";
    let session = chat(&hub, id);
    let mut text = Text(17);
    grow(&hub, &session, &sessions, (18 << 20) + (1 << 20), &mut text);
    let through = session.read_meta(|m| m.last_seq);
    let store = hub.pack_store(id).unwrap();
    let work = root.path().join("whole");
    let (manifest, stats, _) = hub.pack_through(&session, through, &store, &work).unwrap();
    let raw = log_bytes(&sessions, id);
    assert!(stats.encoded_bytes > raw.min(stats.raw_bytes), "one piece only: {stats:?}");
    assert_eq!(stats.kept_segments, 0, "{stats:?}");
    assert!(!work.join("history.ndjson").exists(), "the lines file is removed");

    let want = export_lines(&hub, &session, root.path());
    let fresh = pack::Store::new(root.path().join("fresh"));
    let file = root.path().join("export.ndjson");
    let (one_pass, _) = pack::pack(&fresh, id, &[file], &pack::Params::default(), true).unwrap();
    assert_eq!(manifest, one_pass, "the pieces make the one-pass pack");
    let mut back = Vec::new();
    pack::Pack::open(&store, id).unwrap().cat(&mut back).unwrap();
    assert!(back == want, "the pack reads back as the export's lines");

    // A pack after it keeps every sealed segment the pieces saved.
    let (_, again, _) = hub.pack_through(&session, through, &store, &work).unwrap();
    assert_eq!(again.kept_segments as usize, sealed(&Some(one_pass)), "{again:?}");
}

/// The duress number (`--ignored`, prints; `ACPMUX_DURESS_SESSION=<a session folder>`): a whole
/// pack of a copy of a real chat's log: its time, the most scratch its work folder held, and the
/// process's peak memory (VmHWM).
#[test]
#[ignore]
#[cfg(unix)]
fn duress_whole_pack_of_a_real_chat() {
    // A copy of a real chat (`ACPMUX_DURESS_SESSION`), or one grown here to
    // `ACPMUX_DURESS_SYNTH_MB` with `ACPMUX_DURESS_SEGMENT_MB` log segments (CI has no real chat).
    let src = std::env::var("ACPMUX_DURESS_SESSION").ok().map(PathBuf::from);
    let synth_mb: Option<u64> =
        std::env::var("ACPMUX_DURESS_SYNTH_MB").ok().map(|v| v.parse().unwrap());
    if src.is_none() && synth_mb.is_none() {
        return;
    }
    let id = src
        .as_ref()
        .map_or("duress-synth".into(), |s| s.file_name().unwrap().to_string_lossy().into_owned());
    let root =
        tempfile::tempdir_in(std::env::var("ACPMUX_DURESS_TMP").unwrap_or("/tmp".into())).unwrap();
    let sessions = root.path().join("sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    // The store refuses a group-writable ancestor; the temp folder takes the umask.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for d in [root.path(), sessions.as_path()] {
            std::fs::set_permissions(d, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
    }
    let segment: u64 = std::env::var("ACPMUX_DURESS_SEGMENT_MB")
        .map_or(LOG_SEGMENT, |v| v.parse::<u64>().unwrap() << 20);
    let hub = hub_with(&sessions, segment);
    let session = if let Some(src) = &src {
        let st =
            std::process::Command::new("cp").arg("-a").arg(src).arg(sessions.join(&id)).status();
        assert!(st.is_ok_and(|s| s.success()));
        let _ = std::fs::remove_dir_all(sessions.join(&id).join("history-pack"));
        let meta = hub.store.load(&id).unwrap().expect("a meta");
        let session = hub.make_session(meta);
        hub.sessions.lock().unwrap().insert(id.clone(), session.clone());
        session
    } else {
        let session = chat(&hub, &id);
        let grown = Instant::now();
        grow(&hub, &session, &sessions, synth_mb.unwrap() << 20, &mut Text(0x9e37_79b9_7f4a_7c15));
        println!(
            "DURESS grew {} MB in {:.1}s",
            log_bytes(&sessions, &id) >> 20,
            grown.elapsed().as_secs_f64()
        );
        session
    };
    super::PRODUCTION_SIZES.with(|c| c.set(true));
    let through = session.read_meta(|m| m.last_seq);
    let store = hub.pack_store(&id).unwrap();
    let work = root.path().join("work");
    let done = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let watcher = {
        let (work, done) = (work.clone(), done.clone());
        std::thread::spawn(move || {
            let mut peak = 0u64;
            while !done.load(Ordering::Relaxed) {
                fn size(p: &Path) -> u64 {
                    std::fs::read_dir(p)
                        .into_iter()
                        .flatten()
                        .flatten()
                        .map(|e| match e.metadata() {
                            Ok(m) if m.is_dir() => size(&e.path()),
                            Ok(m) => m.len(),
                            Err(_) => 0,
                        })
                        .sum()
                }
                let n = size(&work);
                peak = peak.max(n);
                std::thread::sleep(Duration::from_millis(20));
            }
            peak
        })
    };
    let started = Instant::now();
    let (manifest, stats, _) = hub.pack_through(&session, through, &store, &work).unwrap();
    let took = started.elapsed();
    done.store(true, Ordering::Relaxed);
    let peak = watcher.join().unwrap();
    let hwm = std::fs::read_to_string("/proc/self/status")
        .unwrap_or_default()
        .lines()
        .find(|l| l.starts_with("VmHWM"))
        .unwrap_or("")
        .to_owned();
    println!(
        "DURESS log={} MB seq={through} segments={} took={:.1}s peak_scratch={} MB {hwm} encoded={} MB",
        log_bytes(&sessions, &id) >> 20,
        manifest.segments.len(),
        took.as_secs_f64(),
        peak >> 20,
        stats.encoded_bytes >> 20,
    );
}

/// The duress number (`--ignored`, prints; `ACPMUX_DURESS_SYNTH_MB=<log size>`): a NIGHTLY
/// update's first seal of a long growing chat (`pack_trust.rs`). A chat grown to the size is
/// sealed (the old daemon's whole pack, timed); its kept trust is rewritten as an earlier build
/// left it (naming that build, no lines version), the daemon's memory of the check cleared, 4 MiB
/// more appended, and the next seal timed, wall and process CPU: what a new build's daemon pays
/// for each growing chat. `scripts/measure/pack-update-seal.sh` runs it against the base too.
#[test]
#[ignore]
#[cfg(unix)]
fn duress_first_seal_after_a_nightly_update() {
    let Some(synth_mb) =
        std::env::var("ACPMUX_DURESS_SYNTH_MB").ok().map(|v| v.parse::<u64>().unwrap())
    else {
        return;
    };
    let root =
        tempfile::tempdir_in(std::env::var("ACPMUX_DURESS_TMP").unwrap_or("/tmp".into())).unwrap();
    let sessions = root.path().join("sessions");
    std::fs::create_dir_all(&sessions).unwrap();
    // The store refuses a group-writable ancestor; the temp folder takes the umask.
    {
        use std::os::unix::fs::PermissionsExt;
        for d in [root.path(), sessions.as_path()] {
            std::fs::set_permissions(d, std::fs::Permissions::from_mode(0o700)).unwrap();
        }
    }
    let hub = hub(&sessions);
    let id = "duress-update";
    let session = chat(&hub, id);
    super::PRODUCTION_SIZES.with(|c| c.set(true));
    let mut text = Text(0x9e37_79b9_7f4a_7c15);
    let started = Instant::now();
    grow(&hub, &session, &sessions, synth_mb << 20, &mut text);
    let grew = started.elapsed();
    let started = Instant::now();
    let first = hub.seal_pack(id).unwrap().unwrap();
    let whole = started.elapsed();
    let path = hub.pack_store(id).unwrap().root().join("checked.json");
    let mut earlier: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    let fields = earlier.as_object_mut().unwrap();
    fields.remove("lines");
    fields.insert("build".into(), json!("0000000 2026-01-01"));
    std::fs::write(&path, serde_json::to_vec(&earlier).unwrap()).unwrap();
    hub.pack_checked.lock().unwrap().clear();
    grow(&hub, &session, &sessions, (synth_mb + 4) << 20, &mut text);
    let cpu = || {
        // SAFETY: getrusage only writes the struct it is given.
        let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
        unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
        let t = |v: libc::timeval| v.tv_sec as f64 + v.tv_usec as f64 / 1e6;
        t(usage.ru_utime) + t(usage.ru_stime)
    };
    let (cpu_before, started) = (cpu(), Instant::now());
    let next = hub.seal_pack(id).unwrap().unwrap();
    let (took, cpu_s) = (started.elapsed(), cpu() - cpu_before);
    println!(
        "DURESS update-seal log={} MB grew={:.1}s whole_seal={:.2}s sealed={} | first seal after the update: extended={} rehashed={} took={:.3}s cpu={:.3}s encoded={} KB",
        log_bytes(&sessions, id) >> 20,
        grew.as_secs_f64(),
        whole.as_secs_f64(),
        first.manifest.segments.iter().filter(|s| s.sealed).count(),
        next.extended,
        // Sealed segments checked against the log again: every kept one, unless trust extended.
        if next.extended { 0 } else { next.stats.kept_segments },
        took.as_secs_f64(),
        cpu_s,
        next.stats.encoded_bytes >> 10,
    );
}

#[test]
fn pack_store_and_seal_do_not_materialize_lazy_fork() {
    use crate::store::{ForkView, HistoryRef, Store};

    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let local = LocalStore::new(sessions.clone(), LOG_SEGMENT).unwrap();
    let view = ForkView::new(Box::new(local));
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let hub = Hub::new(cfg, Box::new(view));

    let parent = chat(&hub, "parent-chat");
    let mut text = Text(0x1234_5678_9abc_def0);
    grow(&hub, &parent, &sessions, 256 << 10, &mut text);
    let fork_seq = parent.read_meta(|m| m.last_seq);
    assert!(fork_seq > 10);

    // Create a lazy fork referencing parent through `fork_seq`.
    let fork_id = "lazy-fork-chat";
    let mut fork_meta: SessionMeta = serde_json::from_value(json!({
        "schema": META_SCHEMA, "id": fork_id, "name": fork_id, "harness": "fake", "cwd": "/w",
        "status": "idle", "createdAt": 2, "updatedAt": 2, "forkSeq": fork_seq, "lastSeq": fork_seq,
    }))
    .unwrap();
    fork_meta.history_from = Some(HistoryRef { session: parent.id.clone(), through_seq: fork_seq });
    hub.store.reserve_reference(fork_id, fork_meta.history_from.as_ref().unwrap()).unwrap();
    hub.store.save(&fork_meta).unwrap();
    let fork = hub.make_session(fork_meta);
    hub.sessions.lock().unwrap().insert(fork_id.to_owned(), fork.clone());
    hub.append(
        &fork,
        "in",
        "agent_message_chunk",
        json!({"jsonrpc": "2.0", "method": "session/update", "params": {
            "sessionId": fork_id, "update": {"sessionUpdate": "agent_message_chunk",
            "content": {"type": "text", "text": "post-fork line"}}}}),
    );

    let fork_events = sessions.join(fork_id).join("events");
    assert!(
        !fork_events.join("000000.ndjson").exists(),
        "precondition: lazy fork has no materialized 000000.ndjson"
    );

    // Opening pack_store and sealing the fork must NOT materialize `000000.ndjson`.
    let _store = hub.pack_store(fork_id).unwrap();
    assert!(
        !fork_events.join("000000.ndjson").exists(),
        "pack_store must use session_path and never materialize a lazy fork"
    );
    let sealed = hub.seal_pack(fork_id).unwrap().unwrap();
    assert!(sealed.manifest.lines > 10);
    assert!(
        !fork_events.join("000000.ndjson").exists(),
        "seal_pack must not materialize a lazy fork"
    );
    // And the pack still reads back every line of the fork (parent prefix + fork suffix).
    let want = export_lines(&hub, &fork, root.path());
    let mut back = Vec::new();
    pack::Pack::open(&hub.pack_store(fork_id).unwrap(), fork_id).unwrap().cat(&mut back).unwrap();
    assert_eq!(back, want, "lazy fork pack must match full exported log");
}

#[test]
fn pack_sweep_throttle_respects_interval_and_clears_on_forget() {
    let root = tempfile::tempdir().unwrap();
    let sessions = root.path().join("sessions");
    let hub = hub(&sessions);
    let id = "throttle-chat";
    let _session = chat(&hub, id);
    let interval = Duration::from_secs(900);

    let store = hub.pack_store(id).unwrap();
    assert!(pack_sweep_due(store.root(), interval), "first sweep is always due");
    note_pack_swept(store.root());
    assert!(!pack_sweep_due(store.root(), interval), "second sweep within interval is skipped");
    assert!(
        pack_sweep_due(store.root(), Duration::ZERO),
        "zero interval (test mode) always sweeps"
    );
    hub.forget_pack_trust(id);
    assert!(pack_sweep_due(store.root(), interval), "forget_pack_trust clears sweep throttle");
}
