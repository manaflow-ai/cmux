use super::*;

/// N1 (the reviewer's test): a chat folder moved in from another acpmux home
/// (`build_adopt::acpmux::merge_sessions` moves a post-update home's chat folders into the
/// adopted home) keeps the other journal's `journalLsn`, which can be above every LSN this home's
/// journal has given. A change saved here must still reach `session.json`: the checkpoint must not
/// take that number for "this image or a newer one is on disk" and drop the change.
#[test]
fn a_change_to_a_chat_moved_in_from_another_home_reaches_session_json() {
    let source = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let source_journal = SimStorage::new(70);
    let store = open(source.path(), &source_journal);
    for n in 1..=10 {
        store.save(&meta(CHAT, &format!("a{n}"), 0)).unwrap_or_else(|e| panic!("{e:#}"));
    }
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    drop(store);
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(71);
    let store = open(home.path(), &journal);
    store.save(&meta("chat-here", "here", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    // The move, as `merge_sessions` makes it: one rename into this home's sessions folder.
    std::fs::rename(
        source.path().join("sessions").join(CHAT),
        home.path().join("sessions").join(CHAT),
    )
    .unwrap_or_else(|e| panic!("{e}"));
    let moved = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(moved.as_deref(), Some("a10"));
    store.save(&meta(CHAT, "b1", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let name = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(name.as_deref(), Some("b1"), "the checkpoint dropped a change it never wrote");
    let on_disk = session_json(home.path(), CHAT).map(|value| value["name"].clone());
    assert_eq!(on_disk, Some(json!("b1")), "session.json kept the moved-in image");
}

/// N1, the replay: the same moved-in chat, a change saved here, a kill before any checkpoint. The
/// replay must write the change over the other journal's image.
#[test]
fn a_replayed_change_to_a_chat_moved_in_from_another_home_reaches_session_json() {
    let source = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let source_journal = SimStorage::new(72);
    let store = open(source.path(), &source_journal);
    for n in 1..=10 {
        store.save(&meta(CHAT, &format!("a{n}"), 0)).unwrap_or_else(|e| panic!("{e:#}"));
    }
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    drop(store);
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(73);
    let store = open(home.path(), &journal);
    store.save(&meta("chat-here", "here", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    std::fs::rename(
        source.path().join("sessions").join(CHAT),
        home.path().join("sessions").join(CHAT),
    )
    .unwrap_or_else(|e| panic!("{e}"));
    store.save(&meta(CHAT, "b1", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(store);
    let store = open(home.path(), &killed);
    let name = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(name.as_deref(), Some("b1"), "the replay dropped a change to a moved-in chat");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let on_disk = session_json(home.path(), CHAT).map(|value| value["name"].clone());
    assert_eq!(on_disk, Some(json!("b1")), "session.json kept the moved-in image");
}

/// N1, a journal made again: the journal folder and its checkpoint removed (a reset), so the new
/// journal gives out LSNs the old one gave. A change saved after the reset must reach
/// `session.json`, whose `journalLsn` is the old journal's.
#[test]
fn a_change_after_the_journal_is_made_again_reaches_session_json() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(74);
    let store = open(home.path(), &journal);
    for n in 1..=10 {
        store.save(&meta(CHAT, &format!("a{n}"), 0)).unwrap_or_else(|e| panic!("{e:#}"));
    }
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    drop(store);
    // The reset: a new journal (another simulated disk) and no checkpoint file.
    std::fs::remove_file(home.path().join("journal-projected.json"))
        .unwrap_or_else(|e| panic!("{e}"));
    let fresh = SimStorage::new(75);
    let store = open(home.path(), &fresh);
    store.save(&meta(CHAT, "b1", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let name = store.load(CHAT).unwrap_or_else(|e| panic!("{e:#}")).map(|meta| meta.name);
    assert_eq!(name.as_deref(), Some("b1"), "a change after a journal reset was dropped");
    let on_disk = session_json(home.path(), CHAT).map(|value| value["name"].clone());
    assert_eq!(on_disk, Some(json!("b1")), "session.json kept the old journal's image");
}

// ---------------------------------------------------------------- review of #35866 (P1-1, P2-1, P2-2)

/// Whether this user can still make a file in a folder of mode 0o500 (root can): the tests
/// below use a folder's mode to make one write fail.
fn mode_stops_writes(folder: &Path) -> bool {
    std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o500))
        .unwrap_or_else(|e| panic!("chmod {}: {e}", folder.display()));
    let probe = folder.join("rsync-review-probe");
    let made = std::fs::File::create(&probe).is_ok();
    let _ = std::fs::remove_file(&probe);
    std::fs::set_permissions(folder, std::fs::Permissions::from_mode(0o700))
        .unwrap_or_else(|e| panic!("chmod {}: {e}", folder.display()));
    !made
}

/// Review of #35866, P1-1 (the reviewer's test): the open's repair leaves a whole log as it is
/// and puts its segments in `Order::read_segments`; the first checkpoint takes them. When that checkpoint fails before
/// `sync_read_segments` (here: a replayed metadata image whose `session.json` cannot be
/// written yet, so `project_metas` fails), the set is dropped, and the next checkpoint that
/// succeeds retires the records of lines that no sync made durable. An OS crash then loses
/// acknowledged lines.
#[test]
fn a_failed_checkpoint_after_the_open_keeps_the_segments_it_read() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    assert!(
        mode_stops_writes(home.path()),
        "this test needs a user that a folder's mode stops (not root)"
    );
    let journal = SimStorage::new(91);
    let store = open(home.path(), &journal);
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for seq in 2..=5 {
        store.append(CHAT, &record(seq, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    // Another chat's metadata change past the checkpoint (its folder made by the save).
    store.save(&meta("chat-b", "renamed", 0)).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(store);
    // chat-b's folder takes no new file for a while: a checkpoint's write of its
    // `session.json` fails (not a failed sync: no freeze).
    let folder = home.path().join("sessions").join("chat-b");
    std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(0o500))
        .unwrap_or_else(|e| panic!("{e}"));
    let store = open(home.path(), &killed);
    // Every checkpoint fails while the folder is so (the checkpointer's first, at once, and
    // this one): whichever ran first took the segments the open read.
    let first = store.flush();
    std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(0o700))
        .unwrap_or_else(|e| panic!("{e}"));
    eprintln!(
        "the checkpoint while chat-b's folder was 0o500: {:?}",
        first.as_ref().err().map(|e| format!("{e:#}"))
    );
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = killed.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    assert_eq!(
        seqs(store.as_ref(), CHAT),
        (1..=5).collect::<Vec<_>>(),
        "a checkpoint retired records whose log lines the open read and no sync made durable (a failed checkpoint dropped Order::read_segments)"
    );
}

/// Review of #35866, P2-1 (the reviewer's test): a freeze while a checkpoint is in flight (held
/// right after its start, where it read its LSN: `HOLD_AFTER_START`). Against the marker design
/// of `f9c6a16d1b8`, the checkpoint went on and at its end removed the marker the freeze had just
/// written; the freeze is a journal record now, which no checkpoint in flight can take back, and
/// a fallback marker is never removed after a freeze of its own run. The restart must write the
/// line again: else its sync reports success for pages the failed sync dropped, and its
/// checkpoint retires the line's record. No timer: the checkpoint is let go after the freeze.
#[test]
fn a_freeze_during_a_checkpoint_still_makes_the_restart_write_the_lines_again() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(92);
    let store: Arc<dyn Store> = Arc::from(open(home.path(), &journal));
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    // A checkpoint in flight (chat-b's record gives it work): held right after its start.
    store.append("chat-b", &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    let (started_tx, started) = std::sync::mpsc::channel();
    let (go, go_rx) = std::sync::mpsc::channel();
    let flusher = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || {
            super::journal_store::HOLD_AFTER_START
                .with(|hold| *hold.borrow_mut() = Some((started_tx, go_rx)));
            store.flush()
        })
    };
    started.recv_timeout(WAIT).unwrap_or_else(|e| panic!("the checkpoint never started: {e}"));
    // Meanwhile a line past that checkpoint's LSN, and a failed sync of its log on this
    // thread (`flush_session`): the store freezes.
    store.append(CHAT, &record(2, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
    let failed = store.flush_session(CHAT);
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(false));
    assert!(failed.is_err(), "flush_session's sync did not fail as the test asked");
    let _ = go.send(());
    let in_flight = flusher.join().unwrap_or_else(|_| panic!("the flush panicked"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // The daemon stops for a restart (no crash); the restart's first checkpoint runs.
    drop(store);
    let store = open(home.path(), &journal);
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    assert_eq!(
        seqs(store.as_ref(), CHAT),
        vec![1, 2],
        "the restart after a failed sync trusted the log and lost an acked line (the checkpoint in flight returned {})",
        if in_flight.is_ok() { "ok" } else { "an error" }
    );
}

/// Review of #35866, P2-2 (the reviewer's test): against the marker design of `f9c6a16d1b8`, the
/// freeze marker was the only thing that made the restart write the lines again, and a failed
/// marker write was only logged. Here the home takes no new file when the log sync fails; on a
/// real disk the marker's own sync can fail with the log's. The freeze is a journal record now,
/// which needs no new file in the home: the restart must still write the lines again.
#[test]
fn a_freeze_in_a_home_that_takes_no_new_file_still_writes_the_lines_again() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    assert!(
        mode_stops_writes(home.path()),
        "this test needs a user that a folder's mode stops (not root)"
    );
    let journal = SimStorage::new(94);
    let store = open(home.path(), &journal);
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for seq in 2..=5 {
        store.append(CHAT, &record(seq, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    std::fs::set_permissions(home.path(), std::fs::Permissions::from_mode(0o500))
        .unwrap_or_else(|e| panic!("{e}"));
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
    let failed = store.flush();
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(false));
    std::fs::set_permissions(home.path(), std::fs::Permissions::from_mode(0o700))
        .unwrap_or_else(|e| panic!("{e}"));
    assert!(failed.is_err(), "the checkpoint went on past a failed log sync");
    // The daemon stops for a restart (no crash); the restart's first checkpoint runs.
    drop(store);
    let store = open(home.path(), &journal);
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    assert_eq!(
        seqs(store.as_ref(), CHAT),
        (1..=5).collect::<Vec<_>>(),
        "the restart after a failed sync in a home that takes no new file trusted the log's pages and lost acked lines"
    );
}

// ---------------------------------------------------------------- delta review of #35866: a refused frozen record

// Delta review of #35866 at `f62feba6e3d` (`r-durability-rsync-reviewer`), finding D1: the
/// shutdown's last checkpoint runs after the journal's seal (`Hub::seal`: `Store::seal`, then
/// `Store::flush`; the daemon's exit past its budget does the same after `Hub::flush`). A log sync
/// that fails in it freezes the store, but the `frozen` record finds the journal closed
/// (`AppendError::Closed`) and only an error is logged. The restart in the same boot takes the
/// whole-log path, its checkpoint's sync of a new descriptor reports success for the pages the
/// failed sync dropped, and it retires their records: an OS crash then loses acknowledged lines.
/// The reviewer's test (branch `fix/r-durability-rsync-review-frozen-record-nomerge`, red at `2fd5a947e69` on macOS fleet 8be47d90 and Linux fleet 4e352aa0).
#[test]
fn a_log_sync_that_fails_in_the_shutdowns_last_checkpoint_keeps_the_rewrite() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(95);
    let store = open(home.path(), &journal);
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // The shutdown's first checkpoint (`Hub::flush`).
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    // Lines that land before the seal (a request on an open connection, an agent past the
    // budget), acknowledged: their records are durable.
    for seq in 2..=5 {
        store.append(CHAT, &record(seq, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // `Hub::seal`: the seal, then a checkpoint. A log sync there would fail (armed before the
    // seal: wherever the last checkpoint runs, after the seal or inside it, its log sync on this
    // thread fails), but the shutdown's last checkpoint syncs no chat log now: it leaves the
    // lines to the next open's replay of the journal and writes no LSN past them, so no failed
    // sync can drop pages the restart would then trust.
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
    store.seal();
    let flushed = store.flush();
    let armed = FAIL_NEXT_LOG_SYNC.with(|fail| fail.replace(false));
    assert!(armed, "the shutdown's last checkpoint synced a chat log");
    flushed.unwrap_or_else(|e| panic!("the flush after the seal failed: {e:#}"));
    // The daemon exits and starts again in the same boot; the restart's first checkpoint runs.
    drop(store);
    let store = open(home.path(), &journal);
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    assert_eq!(
        seqs(store.as_ref(), CHAT),
        (1..=5).collect::<Vec<_>>(),
        "a log sync that failed after the seal journaled no frozen record: the restart trusted the log's pages and lost acked lines"
    );
}

/// The reviewer's test (delta review of #35866, finding D1, the queue-full form, with no test
/// seam in the store): the writer is behind (one sync of a
/// slow or failing disk takes 8 s here) and other chats' lines fill its queue. A request's
/// `flush_session` fails its log sync; its `frozen` record finds the queue full, the wait for the
/// writer (`SEAL_WAIT`, 5 s) ends first, and the retried append finds it full again. Only an error
/// is logged, and the restart in the same boot trusts the log's pages.
#[test]
fn a_frozen_record_while_the_journals_queue_stays_full_keeps_the_rewrite() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(97);
    let small = cmux_journal::Config { max_pending_bytes: 8 * 1024, ..journal_config() };
    let open_small = |sim: &SimStorage| {
        open_with_journal(&config(), home.path(), Arc::new(sim.clone()), small.clone())
            .unwrap_or_else(|e| panic!("open the store: {e:#}"))
    };
    let store = open_small(&journal);
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for seq in 2..=5 {
        store.append(CHAT, &record(seq, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // The writer is behind: each sync takes 8 s, and another chat's lines fill its queue.
    journal.set_sync_delay(Duration::from_secs(8));
    let full = (1..=100_000u64).any(|seq| store.append("chat-b", &record(seq, "queued")).is_err());
    assert!(full, "the journal's queue never filled");
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
    let started = std::time::Instant::now();
    let failed = store.flush_session(CHAT);
    let took = started.elapsed();
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(false));
    journal.set_sync_delay(Duration::ZERO);
    assert!(failed.is_err(), "flush_session's sync did not fail as the test asked");
    eprintln!("the failed flush_session returned after {took:?}");
    // The daemon stops for a restart in the same boot (no crash); the restart's checkpoint runs.
    drop(store);
    let store = open_small(&journal);
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open_small(&crashed);
    assert_eq!(
        seqs(store.as_ref(), CHAT),
        (1..=5).collect::<Vec<_>>(),
        "the frozen record found the journal's queue full twice and was not journaled: the restart trusted the log's pages and lost acked lines"
    );
}

/// Delta review of #35866, finding D1, a seal while a freeze is under way: a request's
/// `flush_session` fails its log sync and stops right before it freezes the store
/// (`HOLD_BEFORE_FREEZE`), and a shutdown seals the store meanwhile (begun by another cause: a
/// signal, an update's handoff). The freeze's `frozen` record must still reach the journal: the
/// journal closes only after the shutdown's last checkpoint, which waits for the sync under way.
/// The sealing thread says when it waits for that sync (`NOTE_BEFORE_SYNCS_WAIT`) or that the
/// seal returned, and only then is the freeze let go on: no timer. Red where the seal closes the
/// journal at once (the record is refused, `AppendError::Closed`).
#[test]
fn a_seal_while_a_freeze_is_under_way_keeps_the_rewrite() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(98);
    let store: Arc<dyn Store> = Arc::from(open(home.path(), &journal));
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for seq in 2..=5 {
        store.append(CHAT, &record(seq, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // A request's flush_session: its log sync fails, and it stops right before it freezes.
    let (arrived_tx, arrived) = std::sync::mpsc::channel();
    let (release, release_rx) = std::sync::mpsc::channel();
    let failing = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || {
            super::journal_store::HOLD_BEFORE_FREEZE
                .with(|hold| *hold.borrow_mut() = Some((arrived_tx, release_rx)));
            FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
            let result = store.flush_session(CHAT);
            FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(false));
            result
        })
    };
    arrived.recv_timeout(WAIT).unwrap_or_else(|e| panic!("the failed sync never froze: {e}"));
    // The shutdown's seal, on another thread: it says when it waits for the sync under way, or
    // that it returned.
    let (events_tx, events) = std::sync::mpsc::channel();
    let sealer = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || {
            NOTE_BEFORE_SYNCS_WAIT.with(|note| *note.borrow_mut() = Some(events_tx.clone()));
            store.seal();
            let _ = events_tx.send("returned");
        })
    };
    let first = events.recv_timeout(WAIT).unwrap_or_else(|e| panic!("no word from the seal: {e}"));
    let _ = release.send(());
    let failed = failing.join().unwrap_or_else(|_| panic!("the failing thread panicked"));
    sealer.join().unwrap_or_else(|_| panic!("the seal panicked"));
    assert!(failed.is_err(), "flush_session's sync did not fail as the test asked");
    // The restart in the same boot; its first checkpoint runs.
    drop(store);
    let store = open(home.path(), &journal);
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    assert_eq!(
        seqs(store.as_ref(), CHAT),
        (1..=5).collect::<Vec<_>>(),
        "a seal while a freeze was under way lost its frozen record (the seal {}): the restart trusted the log's pages and lost acked lines",
        if first == "returned" { "closed the journal at once" } else { "waited for the sync" }
    );
}

/// Delta review of #35866, D1, fail closed: a `frozen` record the journal still refuses (its
/// writer stopped: `AppendError::Closed`; test seam `FAIL_FROZEN_RECORD`) leaves a durable marker
/// (`journal-frozen`) instead, and the restart writes every replayed chat's lines again for it as
/// for the record. The first checkpoint after that restart removes the marker.
#[test]
fn a_refused_frozen_record_falls_back_to_a_durable_marker() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(99);
    let store = open(home.path(), &journal);
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for seq in 2..=5 {
        store.append(CHAT, &record(seq, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    super::journal_store::FAIL_FROZEN_RECORD.with(|fail| fail.set(true));
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
    let failed = store.flush_session(CHAT);
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(false));
    super::journal_store::FAIL_FROZEN_RECORD.with(|fail| fail.set(false));
    assert!(failed.is_err(), "flush_session's sync did not fail as the test asked");
    let marker = home.path().join("journal-frozen");
    assert!(marker.exists(), "a refused frozen record left no marker");
    // The restart in the same boot: the marker makes it write the lines again, and its first
    // checkpoint removes the marker.
    drop(store);
    let store = open(home.path(), &journal);
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    assert!(!marker.exists(), "the checkpoint after the rewrite kept the marker");
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    assert_eq!(
        seqs(store.as_ref(), CHAT),
        (1..=5).collect::<Vec<_>>(),
        "a refused frozen record left the restart nothing: it trusted the log's pages and lost acked lines"
    );
}

/// Delta review of #35866, D1, fail closed, and the bound of #35895: a freeze's fallback marker is
/// written off the failed sync's count, so a checkpoint never waits for its disk writes. A
/// checkpoint in flight (held right after its start, `HOLD_AFTER_START`); another thread's
/// `flush_session` fails its log sync, its `frozen` record is refused (`FAIL_FROZEN_RECORD`), and
/// it stops right before it writes the marker (`HOLD_BEFORE_FROZEN_MARKER`). The checkpoint must
/// return, refused, before that thread goes on; it says if it waits for a sync under way
/// (`NOTE_BEFORE_SYNCS_WAIT`): no timer.
#[test]
fn a_checkpoint_does_not_wait_for_a_freezes_fallback_marker() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(100);
    let store: Arc<dyn Store> = Arc::from(open(home.path(), &journal));
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    store.append(CHAT, &record(2, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // A checkpoint in flight: past its start. It says when it waits for a sync, or that it
    // returned.
    let (started_tx, started) = std::sync::mpsc::channel();
    let (go, go_rx) = std::sync::mpsc::channel();
    let (events_tx, events) = std::sync::mpsc::channel();
    let flusher = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || {
            super::journal_store::HOLD_AFTER_START
                .with(|hold| *hold.borrow_mut() = Some((started_tx, go_rx)));
            NOTE_BEFORE_SYNCS_WAIT.with(|note| *note.borrow_mut() = Some(events_tx.clone()));
            let result = store.flush();
            let _ = events_tx.send("returned");
            result
        })
    };
    started.recv_timeout(WAIT).unwrap_or_else(|e| panic!("the checkpoint never started: {e}"));
    // Another thread's flush_session: its log sync fails, its record is refused, and it stops
    // right before its marker.
    let (arrived_tx, arrived) = std::sync::mpsc::channel();
    let (release, release_rx) = std::sync::mpsc::channel();
    let failing = {
        let store = Arc::clone(&store);
        std::thread::spawn(move || {
            super::journal_store::HOLD_BEFORE_FROZEN_MARKER
                .with(|hold| *hold.borrow_mut() = Some((arrived_tx, release_rx)));
            super::journal_store::FAIL_FROZEN_RECORD.with(|fail| fail.set(true));
            FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
            let result = store.flush_session(CHAT);
            FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(false));
            result
        })
    };
    arrived.recv_timeout(WAIT).unwrap_or_else(|e| panic!("the failed sync never froze: {e}"));
    let _ = go.send(());
    let first =
        events.recv_timeout(WAIT).unwrap_or_else(|e| panic!("no word from the checkpoint: {e}"));
    let _ = release.send(());
    let failed = failing.join().unwrap_or_else(|_| panic!("the failing thread panicked"));
    let checkpointed = flusher.join().unwrap_or_else(|_| panic!("the flush panicked"));
    assert!(failed.is_err(), "flush_session's sync did not fail as the test asked");
    assert_eq!(first, "returned", "a checkpoint waited for a freeze's fallback marker");
    assert!(checkpointed.is_err(), "a checkpoint went past a freeze");
    assert!(home.path().join("journal-frozen").exists(), "the refused record left no marker");
}

// ---------------------------------------------------------------- delta review 2 of #35866: a kill before the freeze is durable

/// The reviewer's test (delta review 2 of #35866 at `a2475c77387`, finding D2, window 1; its
/// repro `rsync_review3_a_kill_while_the_frozen_record_waits_in_the_queue_keeps_the_rewrite`, red
/// on macOS fleet e150f624 and Linux fleet e2ba4960), with a hold instead of a 2 s sync and a
/// 300 ms sleep: a kill while the `frozen` record waits in the journal's queue. The journal's
/// writer is inside a sync of an earlier batch (held, `SimStorage::hold_next_sync`); a request's
/// `flush_session` fails its log sync, and the store freezes: the record is taken into the queue,
/// so no marker is written. A kill before the writer writes it loses it. The restart in the same
/// boot must still not trust the pages the failed sync dropped: after its checkpoint and an OS
/// crash, every acknowledged line is there.
#[test]
fn a_kill_while_the_frozen_record_waits_in_the_queue_keeps_the_lines() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(101);
    let store = open(home.path(), &journal);
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for seq in 2..=5 {
        store.append(CHAT, &record(seq, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    // Acknowledged: their records are durable.
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // The writer is busy: it is inside the sync of chat-b's record, held.
    let (in_sync, release) = journal.hold_next_sync();
    store.append("chat-b", &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    in_sync.recv_timeout(WAIT).unwrap_or_else(|e| panic!("the writer never began its sync: {e}"));
    // A request's flush_session: its log sync fails, the store freezes; the frozen record waits
    // in the queue behind the sync under way.
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
    let failed = store.flush_session(CHAT);
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(false));
    assert!(failed.is_err(), "flush_session's sync did not fail as the test asked");
    // A kill now, before the writer writes the record; the held sync then fails as crashed.
    let killed = journal.restart(Crash::Process);
    drop(release);
    drop(store);
    // The restart in the same boot; its first checkpoint runs.
    let store = open(home.path(), &killed);
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = killed.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    assert_eq!(
        seqs(store.as_ref(), CHAT),
        (1..=5).collect::<Vec<_>>(),
        "a kill while the frozen record waited in the journal's queue: the restart trusted the log's pages and lost acked lines"
    );
}

/// Delta review 2 of #35866, finding D2, window 2 (found by reading; this is its test): a log's
/// close (`close_log`, an eviction, a segment's end) fails its sync and only notes it in the store's
/// `sync_failed` flag; the store freezes at the next checkpoint, which reads the flag (up to 30 s
/// later). A kill before that checkpoint leaves no frozen record and no marker, so the restart in
/// the same boot finds a whole log and must still not trust the pages the failed sync dropped:
/// after its checkpoint and an OS crash, every acknowledged line is there.
#[test]
fn a_kill_after_a_failed_log_close_before_any_checkpoint_keeps_the_lines() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(102);
    let store = open(home.path(), &journal);
    store.append(CHAT, &record(1, "created")).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    for seq in 2..=5 {
        store.append(CHAT, &record(seq, "queued")).unwrap_or_else(|e| panic!("{e:#}"));
    }
    // Acknowledged: their records are durable.
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    // The chat's log closes and its sync fails: only the flag notes it.
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(true));
    store.close_log(CHAT);
    FAIL_NEXT_LOG_SYNC.with(|fail| fail.set(false));
    // A kill now, before any checkpoint reads the flag.
    let killed = journal.restart(Crash::Process);
    drop(store);
    // The restart in the same boot; its first checkpoint runs.
    let store = open(home.path(), &killed);
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let crashed = killed.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    assert_eq!(
        seqs(store.as_ref(), CHAT),
        (1..=5).collect::<Vec<_>>(),
        "a kill after a failed log close and before any checkpoint: the restart trusted the log's pages and lost acked lines"
    );
}

/// A chat with the metadata of a busy one (a busy machine, 2026-11-11: 26 KB per image on average,
/// most of it fields that never change between two saves).
fn busy(id: &str) -> SessionMeta {
    let mut m = meta(id, "busy", 0);
    m.previous_agent_session_ids =
        (0..120).map(|i| format!("01a1c7d1-9867-75c0-8bd4-{i:012x}")).collect();
    m.context_breakdown = Some(json!({
        "categories": (0..60)
            .map(|i| json!({"name": format!("category {i}"), "tokens": i * 1_000, "detail": "x".repeat(40)}))
            .collect::<Vec<_>>(),
    }).into());
    m.config_options = Some(
        serde_json::from_value(json!((0..30)
            .map(|i| json!({"id": format!("option-{i}"), "name": format!("Option {i}"), "description": "y".repeat(60), "options": ["a", "b", "c"]}))
            .collect::<Vec<_>>()))
        .unwrap_or_else(|e| panic!("config options: {e}")),
    );
    m.cmux_context = Some(
        serde_json::from_value(json!((0..60)
            .map(|i| json!({
                "id": format!("part-{i}"), "source": format!("/w/docs/{}/{i}.md", "z".repeat(60)),
                "label": format!("context part {i}: {}", "z".repeat(60)), "tokens": i * 100,
                "included": true, "editable": false, "measurement": "estimated",
            }))
            .collect::<Vec<_>>()))
        .unwrap_or_else(|e| panic!("context parts: {e}")),
    );
    m
}

fn written_meta() -> u64 {
    meta_parts::WRITTEN.with(std::cell::Cell::get)
}

/// The changes a busy chat's metadata takes most (a busy machine's journal, 2026-11-11): one counter
/// or flag at a time.
fn change(m: &mut SessionMeta, n: u64) {
    match n % 4 {
        0 => m.hibernated_ms = 1_000 + n,
        1 => m.seen_seq = Some(n),
        2 => {
            m.last_seq = n;
            m.updated_at = 2 + n;
        }
        _ => m.status = if n % 8 == 3 { SessionStatus::Running } else { SessionStatus::Idle },
    }
}

/// The harness of the before and after (cmuxterm-hq#9262, #9263): journal bytes per metadata
/// change of a busy chat, over 200 one-field changes with checkpoints between them. Before, every
/// change journaled the whole image. After, a change journals the fields it changed (the first
/// change after a checkpoint, the whole image again); a save that changes nothing journals
/// nothing. The chat then reads back whole after a crash.
#[test]
fn a_metadata_change_journals_the_fields_it_changed_not_the_whole_image() {
    const CHANGES: u64 = 200;
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(81);
    let store = open(home.path(), &journal);
    let mut m = busy(CHAT);
    let before = written_meta();
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    let whole = written_meta() - before;
    let before = written_meta();
    for n in 0..CHANGES {
        change(&mut m, n);
        store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
        if n % 50 == 24 {
            // A checkpoint writes `session.json` and retires the image: the next change journals
            // a whole image again, then patches over that.
            store.flush().unwrap_or_else(|e| panic!("{e:#}"));
        }
    }
    let per_change = (written_meta() - before) / CHANGES;
    let before = written_meta();
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    let no_op = written_meta() - before;
    eprintln!(
        "STRESS journal bytes per metadata change: before {whole} (the whole image), after {per_change}; a save that changes nothing: {no_op}"
    );
    assert!(whole > 20_000, "the busy fixture is {whole} bytes");
    assert!(per_change * 20 < whole, "a change journaled {per_change} bytes, the image is {whole}");
    assert_eq!(no_op, 0, "a save that changed nothing journaled {no_op} bytes");

    // The image after the last checkpoint and its patches replay.
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let crashed = journal.restart(Crash::Os);
    drop(store);
    sync_model::os_crash(&home.path().join("sessions"));
    let store = open(home.path(), &crashed);
    let loaded = store
        .load(CHAT)
        .unwrap_or_else(|e| panic!("{e:#}"))
        .unwrap_or_else(|| panic!("the chat is gone"));
    assert_eq!(
        serde_json::to_value(&loaded).unwrap_or_default(),
        serde_json::to_value(&m).unwrap_or_default(),
        "the chat read back after a crash is not its last image"
    );
}

/// Patches replay over their whole image, a removed field staying removed, and a chat's first
/// change after a checkpoint is a whole image (its chain never starts at the file).
#[test]
fn patches_replay_over_their_image() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(82);
    let store = open(home.path(), &journal);
    // chat-b: its whole image retired by a checkpoint, then changes.
    let mut b = busy("chat-b");
    store.save(&b).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    // chat-a: its whole image and its patches all after the last checkpoint.
    let mut a = busy("chat-a");
    store.save(&a).unwrap_or_else(|e| panic!("{e:#}"));
    for n in 0..9 {
        change(&mut b, n);
        let before = written_meta();
        store.save(&b).unwrap_or_else(|e| panic!("{e:#}"));
        let wrote = written_meta() - before;
        if n == 0 {
            assert!(wrote > 20_000, "the first change after a checkpoint journaled {wrote} bytes");
        } else {
            assert!(wrote < 1_000, "a change journaled {wrote} bytes");
        }
    }
    // A field removed is removed by the replay too.
    b.seen_seq = None;
    store.save(&b).unwrap_or_else(|e| panic!("{e:#}"));
    for n in 0..9 {
        change(&mut a, n);
        a.name = format!("renamed {n}");
        store.save(&a).unwrap_or_else(|e| panic!("{e:#}"));
    }
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(store);
    let store = open(home.path(), &killed);
    for (id, want) in [("chat-a", &a), ("chat-b", &b)] {
        let loaded = store
            .load(id)
            .unwrap_or_else(|e| panic!("{e:#}"))
            .unwrap_or_else(|| panic!("{id} is gone"));
        assert_eq!(
            serde_json::to_value(&loaded).unwrap_or_default(),
            serde_json::to_value(want).unwrap_or_default(),
            "{id} read back after a kill is not its last image"
        );
    }
    // The checkpoint writes the rebuilt images.
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let on_disk = session_json(home.path(), "chat-b").unwrap_or_else(|| panic!("no session.json"));
    assert_eq!(on_disk["hibernatedMs"], json!(b.hibernated_ms));
    assert!(on_disk.get("seenSeq").is_none(), "a removed field came back: {on_disk}");
}

/// A `session.json` written outside the store: the next save journals a whole image (a patch
/// over it would name an image the file does not hold), and the image of a change after a
/// checkpoint whose file another writer then replaces goes aside instead of over it.
#[test]
fn a_session_json_written_outside_the_store_is_never_patched_over() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(83);
    let store = open(home.path(), &journal);
    let mut m = busy(CHAT);
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let path = home.path().join("sessions").join(CHAT).join("session.json");
    // Another writer (an older build) replaces the file, same folder.
    let mut outside = meta(CHAT, "outside", 0);
    outside.hibernated_ms = 7;
    std::fs::write(&path, serde_json::to_vec(&outside).unwrap_or_default())
        .unwrap_or_else(|e| panic!("{e}"));
    change(&mut m, 0);
    let before = written_meta();
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    let next = written_meta() - before;
    assert!(next > 20_000, "the save after an outside write journaled a {next}-byte patch");
    // Patches after it replay over that whole image.
    change(&mut m, 1);
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(store);
    // The checkpoint the replay asks for runs on the checkpointer's thread, at background
    // priority: under load it can come after the saves below and retire their records before
    // the kill, and then nothing replays to go aside. Wait for it first.
    let store = open_after_replay_checkpoint(home.path(), &killed);
    let loaded = store
        .load(CHAT)
        .unwrap_or_else(|e| panic!("{e:#}"))
        .unwrap_or_else(|| panic!("the chat is gone"));
    assert_eq!(
        serde_json::to_value(&loaded).unwrap_or_default(),
        serde_json::to_value(&m).unwrap_or_default(),
        "the replay lost the changes after an outside write"
    );

    // A change after a checkpoint is a whole image: a file another writer then puts there is
    // not written over, and the image goes aside.
    change(&mut m, 2);
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    change(&mut m, 3);
    let before = written_meta();
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    let next = written_meta() - before;
    assert!(
        next > 20_000,
        "the save after a checkpoint journaled a {next}-byte patch over the file"
    );
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = killed.restart(Crash::Process);
    drop(store);
    std::fs::write(&path, serde_json::to_vec(&outside).unwrap_or_default())
        .unwrap_or_else(|e| panic!("{e}"));
    let store = open(home.path(), &killed);
    let loaded = store
        .load(CHAT)
        .unwrap_or_else(|e| panic!("{e:#}"))
        .unwrap_or_else(|| panic!("the chat is gone"));
    assert_eq!(loaded.name, "outside", "an image was written over a file another writer wrote");
    let aside = std::fs::read_dir(home.path().join("journal-unapplied"))
        .map(|dir| dir.flatten().count())
        .unwrap_or_default();
    assert!(aside > 0, "the image was not kept aside");
}

/// A transfer's swap that is undone (the folder renamed aside, then back, same identity) while
/// the checkpoint kept the chat's image aside: that image never reached the folder's
/// `session.json`, so the next change is a whole image, and the chat reads back after a kill.
#[test]
fn a_change_after_an_image_kept_aside_is_whole() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(84);
    let store = open(home.path(), &journal);
    let mut m = busy(CHAT);
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    change(&mut m, 0);
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    let sessions = home.path().join("sessions");
    let aside = sessions.join(format!(".{CHAT}.replacement-backup"));
    std::fs::rename(sessions.join(CHAT), &aside).unwrap_or_else(|e| panic!("{e}"));
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    std::fs::rename(&aside, sessions.join(CHAT)).unwrap_or_else(|e| panic!("{e}"));
    change(&mut m, 1);
    let before = written_meta();
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    let next = written_meta() - before;
    assert!(next > 20_000, "the change after a kept-aside image journaled a {next}-byte patch");
    assert!(store.wait_durable(WAIT).unwrap_or_else(|e| panic!("{e:#}")), "never durable");
    let killed = journal.restart(Crash::Process);
    drop(store);
    let store = open(home.path(), &killed);
    let loaded = store
        .load(CHAT)
        .unwrap_or_else(|e| panic!("{e:#}"))
        .unwrap_or_else(|| panic!("the chat is gone"));
    assert_eq!(
        serde_json::to_value(&loaded).unwrap_or_default(),
        serde_json::to_value(&m).unwrap_or_default(),
        "the chat read back after a kill is not its last image"
    );
}

/// An idle daemon writes nothing (idle-gpu-disk; Leo, 2026-11-18: "disk growth too i feel
/// like"): the same image saved again journals nothing, also right after a checkpoint wrote its
/// `session.json`.
#[test]
fn the_same_metadata_saved_twice_journals_once() {
    let home = tempfile::tempdir().unwrap_or_else(|e| panic!("tempdir: {e}"));
    let journal = SimStorage::new(83);
    let store = open(home.path(), &journal);
    let m = busy(CHAT);
    let before = written_meta();
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    assert!(written_meta() > before, "the first save journaled nothing");
    let before = written_meta();
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    assert_eq!(written_meta() - before, 0, "the same image saved again journaled");
    store.flush().unwrap_or_else(|e| panic!("{e:#}"));
    let before = written_meta();
    store.save(&m).unwrap_or_else(|e| panic!("{e:#}"));
    assert_eq!(written_meta() - before, 0, "the same image saved after a checkpoint journaled");
}
