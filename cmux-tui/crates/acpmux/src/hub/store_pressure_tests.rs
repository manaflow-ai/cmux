//! The store's size cap (`hub/store_pressure.rs`): a store over its cap compacts and cold-archives
//! its closed chats, oldest first, and leaves open chats whole.

use super::*;
use crate::config::{Config, StoreMode};

fn pressure(free: u64, store: Option<u64>, cap: Option<u64>, floor: Option<u8>) -> Pressure {
    Pressure { free, total: 1000, store_bytes: store, cap, floor_percent: floor }
}

#[test]
fn over_and_relieved_follow_the_cap_and_the_floor() {
    // Under the cap, above the floor with margin: nothing to do.
    assert!(!pressure(500, Some(100), Some(250), Some(15)).over());
    assert!(pressure(500, Some(100), Some(250), Some(15)).relieved());
    // Over the cap.
    assert!(pressure(500, Some(300), Some(250), Some(15)).over());
    // Under the cap but not 90% under it: a pass under way goes on.
    assert!(!pressure(500, Some(240), Some(250), Some(15)).relieved());
    // Under the free floor (15% of 1000 is 150).
    assert!(pressure(100, None, None, Some(15)).over());
    // Above the floor but inside its margin (20%): not over, not relieved.
    assert!(!pressure(170, None, None, Some(15)).over());
    assert!(!pressure(170, None, None, Some(15)).relieved());
    // Both off: never over.
    assert!(!pressure(0, None, None, None).over());
}

#[test]
fn cold_archive_runs_on_a_new_or_worsening_breach() {
    let at = |free, bytes| pressure(free, Some(bytes), Some(1_000), Some(15));
    let mut archive = ArchivePressure::default();
    assert!(!archive.rose(at(200, 1_000)));
    assert!(archive.rose(at(200, 1_001)));
    archive.observe(at(140, 1_030), true);
    assert!(!archive.rose(at(140, 1_030)), "steady pressure");
    assert!(!archive.rose(at(141, 1_029)), "both limits improved");
    assert!(!archive.rose(at(141, 1_039)), "store size rose by less than one percent of the cap");
    assert!(archive.rose(at(141, 1_040)), "store pressure rose despite more disk space");
    assert!(archive.rose(at(139, 1_029)), "disk pressure rose despite a smaller store");
    archive.observe(at(200, 1_030), false);
    assert!(archive.rose(at(149, 1_029)), "the free floor was breached again");
    assert!(!archive.rose(at(200, 1_031)), "the store is still over its cap");
    archive.observe(at(140, 1_030), true);
    archive.observe(at(140, 1_000), false);
    assert!(archive.rose(at(140, 1_001)), "the store cap was breached again");
    assert!(!archive.rose(at(140, 1_000)), "the disk is still under its floor");
}

#[test]
fn steady_pressure_allows_a_bounded_archive_recheck() {
    let pressure = pressure(100, Some(300), Some(250), Some(15));
    let at = Instant::now();
    let mut archive = ArchivePressure::default();
    assert!(archive.due(pressure, at));
    archive.observe(pressure, true);
    archive.last_pass = Some(at);
    assert!(!archive.due(pressure, at + ARCHIVE_RETRY_GAP));
    assert!(!archive.due(pressure, at + STUCK_CHECK_MAX - Duration::from_secs(1)));
    assert!(archive.due(pressure, at + STUCK_CHECK_MAX));
    archive.last_pass = Some(at + STUCK_CHECK_MAX);
    assert!(!archive.due(pressure, at + STUCK_CHECK_MAX));
}

#[test]
fn cold_archive_attempts_have_a_per_chat_cooldown() {
    let mut archive = ArchivePressure::default();
    let start = Instant::now();
    let later = start + ARCHIVE_RETRY_GAP;
    assert!(archive.start_attempt("chat-a", start));
    assert!(archive.start_attempt("chat-b", start + Duration::from_secs(1)));
    assert!(!archive.start_attempt("chat-a", later - Duration::from_secs(1)));
    archive.expire_attempts(later);
    assert_eq!(archive.attempts.len(), 1);
    assert!(!archive.start_attempt("chat-b", later));
    assert!(archive.start_attempt("chat-a", later));
}

#[test]
fn wakes_measure_at_most_once_a_wake_gap_while_the_store_is_not_stuck() {
    use super::store_pressure::{CHECK_EVERY, PressureClock, WAKE_GAP};
    let at = std::time::Instant::now();
    let mut clock = PressureClock::default();
    // No pressure, or a pass that relieved it: a wake measures again after WAKE_GAP.
    clock.measured(at, false, false);
    assert!(!clock.due(at + WAKE_GAP / 2));
    assert!(clock.due(at + WAKE_GAP));
    // A wake that came too soon waits for the rest of the gap; with none, CHECK_EVERY.
    assert_eq!(clock.wait(at + WAKE_GAP / 2, true), WAKE_GAP / 2);
    assert_eq!(clock.wait(at + WAKE_GAP / 2, false), CHECK_EVERY);
    // A pass that failed (a panic) backs off as a stuck one does.
    clock.measured(at, true, false);
    assert!(!clock.due(at + WAKE_GAP));
    assert!(clock.due(at + CHECK_EVERY));
}

/// cmux#74402: a disk under the floor from files acpmux does not hold. Every pass is stuck (still
/// over, nothing freed), so each doubles the wait, up to an hour: a day of it is under 30 passes,
/// not 288. A pass that frees something, or no pressure, starts over.
#[test]
fn stuck_passes_back_off_to_an_hour_and_progress_starts_over() {
    use super::store_pressure::{CHECK_EVERY, PressureClock, STUCK_CHECK_MAX, WAKE_GAP};
    let mut clock = PressureClock::default();
    let mut at = std::time::Instant::now();
    let mut gaps = Vec::new();
    let mut passes = 0u32;
    let day = at + std::time::Duration::from_secs(24 * 60 * 60);
    while at < day {
        clock.measured(at, true, false);
        passes += 1;
        let mut next = at + WAKE_GAP;
        while !clock.due(next) {
            next += WAKE_GAP;
        }
        gaps.push(next - at);
        at = next;
    }
    assert_eq!(gaps[0], CHECK_EVERY);
    assert_eq!(gaps[1], CHECK_EVERY * 2);
    assert_eq!(*gaps.last().unwrap(), STUCK_CHECK_MAX);
    assert!(gaps.windows(2).all(|w| w[0] <= w[1]), "{gaps:?}");
    assert!(passes < 30, "{passes} passes in a day");
    // A pass that freed something while still over: back to CHECK_EVERY.
    clock.measured(at, true, true);
    assert!(clock.due(at + CHECK_EVERY));
    // Stuck again, then no pressure at all: back to WAKE_GAP.
    clock.measured(at, true, false);
    clock.measured(at, true, false);
    assert!(!clock.due(at + CHECK_EVERY));
    clock.measured(at, false, false);
    assert!(clock.due(at + WAKE_GAP));
}

/// The backoff outlives a daemon start: a restart in the middle of a stuck run waits out the
/// rest of the stuck gap, it does not measure at once and start over at CHECK_EVERY.
#[test]
fn the_pass_clock_survives_a_restart() {
    use super::store_pressure::{CHECK_EVERY, PressureClock, WAKE_GAP};
    let at = std::time::Instant::now();
    let at_ms = 1_800_000_000_000u64;
    let mut clock = PressureClock::default();
    for _ in 0..4 {
        clock.measured(at, true, false);
    }
    // Four stuck passes: the next waits CHECK_EVERY * 8.
    assert!(!clock.due(at + CHECK_EVERY * 7));
    assert!(clock.due(at + CHECK_EVERY * 8));
    let saved = clock.saved(at, at_ms);
    // A new daemon ten minutes later, with its own Instant base.
    let ten = std::time::Duration::from_secs(600);
    let later = std::time::Instant::now() + ten;
    let later_ms = at_ms + 600_000;
    let back = PressureClock::restored(&saved, later, later_ms);
    assert!(!back.due(later), "a restart does not measure at once");
    assert!(!back.due(later + CHECK_EVERY * 8 - ten - WAKE_GAP));
    assert!(back.due(later + CHECK_EVERY * 8 - ten));
    // Progress after the restart starts over as before.
    let mut back = back;
    back.measured(later, true, true);
    assert!(back.due(later + CHECK_EVERY));
    // Nothing saved, or garbage: a fresh clock, which measures at once.
    assert!(PressureClock::restored(&Value::Null, later, later_ms).due(later));
    assert!(PressureClock::restored(&json!({"lastMs": "x"}), later, later_ms).due(later));
    // A saved time in the future (the clock set back) counts as now.
    let ahead = PressureClock::restored(
        &json!({"lastMs": later_ms + 3_600_000, "stillOver": true, "stuck": 1}),
        later,
        later_ms,
    );
    assert!(!ahead.due(later) && ahead.due(later + CHECK_EVERY));
}

#[test]
fn the_pass_clock_round_trips_through_its_file() {
    use super::store_pressure::{CHECK_EVERY, PressureClock};
    let dir = std::env::temp_dir().join(format!("acpmux-pressure-clock-{}", uuid::Uuid::now_v7()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join(super::store_pressure::CLOCK_FILE);
    assert!(PressureClock::load(&path).due(std::time::Instant::now()), "no file: fresh");
    let mut clock = PressureClock::default();
    let at = std::time::Instant::now();
    clock.measured(at, true, false);
    clock.measured(at, true, false);
    clock.save(&path);
    let back = PressureClock::load(&path);
    let now = std::time::Instant::now();
    assert!(!back.due(now + CHECK_EVERY), "two stuck passes: CHECK_EVERY * 2");
    assert!(back.due(now + CHECK_EVERY * 2 + std::time::Duration::from_secs(5)));
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_pass_freed_when_it_archived_or_the_store_shrank() {
    use super::store_pressure::pass_freed;
    let report = |archived: u64, before: u64, after: u64| {
        json!({
            "coldArchived": archived,
            "before": {"storeBytes": before},
            "after": {"storeBytes": after},
        })
    };
    assert!(!pass_freed(&report(0, 100, 100)));
    assert!(!pass_freed(&report(0, 100, 120)), "chats still writing grew it");
    const GB: u64 = 1 << 30;
    assert!(pass_freed(&report(0, 17 * GB, 16 * GB)));
    assert!(
        !pass_freed(&report(0, 17 * GB, 17 * GB - 60 * 1024 * 1024)),
        "recompaction churn of a few MB is not freeing: it must not reset the stuck backoff"
    );
    assert!(pass_freed(&report(2, 100, 100)));
    let uncapped = json!({
        "coldArchived": 0,
        "before": {"storeBytes": null},
        "after": {"storeBytes": null},
    });
    assert!(!pass_freed(&uncapped));
}

#[test]
fn the_settings_default_to_a_quarter_of_the_disk_and_15_percent() {
    let mut store = crate::config::StoreConfig::default();
    assert_eq!(store.store_cap(4000), Some(1000));
    assert_eq!(store.free_floor_percent(), Some(15));
    store.max_bytes = Some(0);
    store.min_free_percent = Some(0);
    assert_eq!((store.store_cap(4000), store.free_floor_percent()), (None, None));
    store.max_bytes = Some(7);
    assert_eq!(store.store_cap(4000), Some(7));
    let parsed: crate::config::StoreConfig =
        serde_json::from_value(json!({"maxBytes": 9, "minFreePercent": 3})).unwrap();
    assert_eq!((parsed.max_bytes, parsed.min_free_percent), (Some(9), Some(3)));
}

#[tokio::test]
async fn a_store_over_its_cap_archives_closed_chats_and_compacts_open_ones_in_place() {
    let root = std::env::temp_dir().join(format!("acpmux-pressure-{}", uuid::Uuid::now_v7()));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, &root).unwrap();
    let text = "x".repeat(200_000);
    for (id, status) in [("closed-a", "closed"), ("closed-b", "closed"), ("open", "idle")] {
        let meta = json!({
            "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "claude",
            "cwd": "/tmp", "status": status, "createdAt": 1, "updatedAt": 2,
        });
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
        for seq in 1..=3 {
            let record = crate::store::EventRecord {
                seq,
                at: 2,
                dir: "in".into(),
                kind: "claude.raw".into(),
                msg: json!({"text": text}),
                host_seq: None,
            };
            store.append(id, &record).unwrap();
        }
        // Keep a real prompt through compaction for the held archive candidate.
        if id == "closed-b" {
            store
                .append(
                    id,
                    &crate::store::EventRecord {
                        seq: 4,
                        at: 3,
                        dir: "mux".into(),
                        kind: "user_message".into(),
                        msg: json!({"text": "keep this prompt"}),
                        host_seq: None,
                    },
                )
                .unwrap();
        }
        store.close_log(id);
    }
    drop(store);
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    for id in ["closed-a", "closed-b", "open"] {
        let _ = hub.events(id, 0, 10).unwrap();
    }
    // A cap of one byte: always over; the floor off so the test machine's disk plays no part.
    let mut store_cfg = cfg.store.clone();
    store_cfg.max_bytes = Some(1);
    store_cfg.min_free_percent = Some(0);
    let before = hub.store_pressure(&store_cfg).unwrap();
    assert!(before.over(), "{before:?}");
    let open_bytes_before =
        super::store_pressure::tests_dir_bytes(&hub.store.session_path("open").unwrap());

    let relieve = hub.clone();
    let cfg2 = store_cfg.clone();
    let (report, next_report, retry_report) = tokio::task::spawn_blocking(move || {
        let mut archive = ArchivePressure::default();
        // A recently read closed chat must stay whole on the first pass.
        relieve.cold_recent.lock().unwrap().note("closed-b", now_ms());
        let report = relieve.relieve_store_pressure(&cfg2, &mut archive);
        assert!(!relieve.store.is_cold("closed-b"), "recently read chat was archived");
        let next_report = relieve.relieve_store_pressure(&cfg2, &mut archive);
        assert!(!relieve.store.is_cold("closed-b"));
        // Expire the in-memory hold and advance the pass clock without sleeping
        // or writing to the store. The same breach must now make progress.
        relieve
            .cold_recent
            .lock()
            .unwrap()
            .note("closed-b", now_ms().saturating_sub(crate::hub::cold_archive::REARCHIVE_HOLD_MS));
        archive.last_pass = Instant::now().checked_sub(STUCK_CHECK_MAX);
        let retry_report = relieve.relieve_store_pressure(&cfg2, &mut archive);
        assert!(relieve.store.is_cold("closed-b"), "eligible chat was never archived");
        (report, next_report, retry_report)
    })
    .await
    .unwrap();
    let report = report.expect("a pass ran");
    assert_eq!(report["coldArchiveRan"], json!(true));
    assert_eq!(next_report.expect("still over the cap")["coldArchiveRan"], json!(false));
    let retry_report = retry_report.expect("steady breach gets another pass");
    assert_eq!(retry_report["coldArchiveRan"], json!(true));
    assert!(retry_report["coldArchived"].as_u64().is_some_and(|n| n >= 1));
    let after = report["after"]["storeBytes"].as_u64().unwrap();
    assert!(after < before.store_bytes.unwrap(), "{report}");
    assert_eq!(report["stillOver"], json!(true), "a one-byte cap stays over: {report}");
    // A pass that leaves the store still over waits CHECK_EVERY for the next, whatever wakes
    // (chats closing) come before it: no more walks of every chat folder each few seconds.
    let at = std::time::Instant::now();
    let mut clock = super::store_pressure::PressureClock::default();
    assert!(clock.due(at), "the first wake measures at once");
    let freed = super::store_pressure::pass_freed(&report);
    clock.measured(at, report["stillOver"] == json!(true), freed);
    assert!(!clock.due(at + super::store_pressure::WAKE_GAP));
    assert!(!clock.due(at + super::store_pressure::CHECK_EVERY / 2));
    assert!(clock.due(at + super::store_pressure::CHECK_EVERY));
    let later = at + std::time::Duration::from_secs(10);
    assert_eq!(
        clock.wait(later, true),
        super::store_pressure::CHECK_EVERY - std::time::Duration::from_secs(10)
    );
    // The open chat nothing uses is compacted in place once closed chats did not relieve the
    // store (#78794): its raw lines go, and it stays open and out of the cold archive.
    let open_bytes_after =
        super::store_pressure::tests_dir_bytes(&hub.store.session_path("open").unwrap());
    assert!(open_bytes_after < open_bytes_before, "{open_bytes_after} {open_bytes_before}");
    assert_eq!(report["liveCompacted"]["chats"], json!(1), "{report}");
    let open = hub.resolve("open").unwrap();
    assert_eq!(open.meta().status, SessionStatus::Idle);
    assert!(open.meta().cold.is_none() && !hub.store.is_cold("open"), "an open chat was archived");
    // Both closed chats still read back their messages.
    for id in ["closed-a", "closed-b"] {
        let session = hub.resolve(id).unwrap();
        assert_eq!(session.meta().status, SessionStatus::Closed);
    }
    // Under no cap and no floor, no pass runs.
    let mut off = cfg.store.clone();
    off.max_bytes = Some(0);
    off.min_free_percent = Some(0);
    let relieve = hub.clone();
    assert!(
        tokio::task::spawn_blocking(move || {
            relieve.relieve_store_pressure(&off, &mut ArchivePressure::default())
        })
        .await
        .unwrap()
        .is_none()
    );
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// cmux#65717 (2026-11-28): every chat that closes wakes the check, and each wake walked the whole
/// store; a daemon taking over 646 chats spent most of a core on it. A wake now measures with one
/// `statvfs` and no walk while the last walk is recent and bounds the store under its cap (a stuck
/// store's backoff is [`PressureClock`]'s, `stuck_passes_back_off_to_an_hour_and_progress_starts_over`).
#[tokio::test]
async fn wakes_under_the_cap_walk_the_store_once() {
    let root = std::env::temp_dir().join(format!("acpmux-pressure-{}", uuid::Uuid::now_v7()));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, &root).unwrap();
    for i in 0..20 {
        let id = format!("chat-{i}");
        let meta = json!({
            "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "claude",
            "cwd": "/tmp", "status": "closed", "createdAt": 1, "updatedAt": 2,
        });
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
        let record = crate::store::EventRecord {
            seq: 1,
            at: 2,
            dir: "in".into(),
            kind: "agent_message_chunk".into(),
            msg: json!({"text": "x".repeat(1000)}),
            host_seq: None,
        };
        store.append(&id, &record).unwrap();
        store.close_log(&id);
    }
    drop(store);
    let hub = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    // A cap far over the store: the first wake walks, the next ones bound it from that walk. The
    // floor is off so the disk plays no other part.
    let mut roomy = cfg.store.clone();
    roomy.max_bytes = Some(4 << 30);
    roomy.min_free_percent = Some(0);
    let mut archive = ArchivePressure::default();
    const WAKES: usize = 50;
    for _ in 0..WAKES {
        let relieve = hub.clone();
        let store = roomy.clone();
        let (report, back) = tokio::task::spawn_blocking(move || {
            let report = relieve.relieve_store_pressure(&store, &mut archive);
            (report, archive)
        })
        .await
        .unwrap();
        archive = back;
        assert!(report.is_none(), "a store under its cap ran a pass");
    }
    let walks = hub.store_pressure_memo.lock().unwrap().walks;
    eprintln!("store-walks-per-wake: {walks} walks over {WAKES} wakes");
    assert!(walks <= 1, "{WAKES} wakes walked the store {walks} times");
    hub.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// cmux#85724: an idle daemon under its cap walked its whole store every [`CHECK_EVERY`] and again
/// at each start (NIGHTLY's daemon is taken over about every 40 minutes; a 55k-file store is a
/// 10 s walk). The walk now bounds the store for [`WALK_TRUSTED`], and the next daemon reads it
/// back from the pass clock's file: checks for the next hour, across a restart, walk nothing.
///
/// [`CHECK_EVERY`]: super::store_pressure::CHECK_EVERY
/// [`WALK_TRUSTED`]: super::store_pressure::WALK_TRUSTED
#[tokio::test]
async fn an_idle_store_is_walked_at_most_once_an_hour_across_restarts() {
    use super::store_pressure::{CHECK_EVERY, PressureClock, WALK_TRUSTED};
    let root = std::env::temp_dir().join(format!("acpmux-pressure-{}", uuid::Uuid::now_v7()));
    let mut cfg = Config::default();
    cfg.store.mode = StoreMode::Local;
    let store = crate::store::open(&cfg.store, &root).unwrap();
    for i in 0..5 {
        let id = format!("chat-{i}");
        let meta = json!({
            "schema": crate::store::META_SCHEMA, "id": id, "name": id, "harness": "claude",
            "cwd": "/tmp", "status": "closed", "createdAt": 1, "updatedAt": 2,
        });
        store.save(&serde_json::from_value(meta).unwrap()).unwrap();
    }
    drop(store);
    let mut roomy = cfg.store.clone();
    roomy.max_bytes = Some(4 << 30);
    roomy.min_free_percent = Some(0);
    let check = |hub: Arc<Hub>| {
        let store = roomy.clone();
        async move {
            tokio::task::spawn_blocking(move || {
                hub.relieve_store_pressure(&store, &mut ArchivePressure::default())
            })
            .await
            .unwrap()
        }
    };

    // The first daemon walks once, and its clock file keeps that walk.
    let first = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    assert!(check(first.clone()).await.is_none());
    let walked = first.store_pressure_memo.lock().unwrap().walk;
    assert_eq!(first.store_pressure_memo.lock().unwrap().walks, 1);
    let path = first.pressure_clock_path().unwrap();
    let mut clock = PressureClock::default();
    clock.measured(std::time::Instant::now(), false, false);
    first.keep_walk(&mut clock);
    assert_eq!(clock.walk, walked);
    clock.save(&path);
    first.shutdown_all().await;

    // The daemon that takes over reads it back: its first check walks nothing.
    let next = Hub::new(cfg.clone(), crate::store::open(&cfg.store, &root).unwrap());
    let back = PressureClock::load(&path);
    let kept = back.walk.expect("the clock file keeps the last walk");
    assert_eq!((kept.1, kept.2), (walked.unwrap().1, walked.unwrap().2));
    next.adopt_kept_walk(&back);
    assert!(check(next.clone()).await.is_none());
    assert_eq!(next.store_pressure_memo.lock().unwrap().walks, 0, "a take-over walked the store");

    // A walk older than CHECK_EVERY, younger than WALK_TRUSTED, still bounds it.
    let aged = |age: std::time::Duration| {
        let mut memo = next.store_pressure_memo.lock().unwrap();
        let (_, bytes, free) = memo.walk.unwrap();
        // A host whose clock has no instant that old (none on unix): the rest is not checked.
        let at = std::time::Instant::now().checked_sub(age)?;
        memo.walk = Some((at, bytes, free));
        Some(())
    };
    if aged(WALK_TRUSTED + std::time::Duration::from_secs(1)).is_none() {
        eprintln!("this host's clock has no instant an hour old: aged walks not checked");
        next.shutdown_all().await;
        let _ = std::fs::remove_dir_all(&root);
        return;
    }
    aged(CHECK_EVERY * 6);
    assert!(check(next.clone()).await.is_none());
    assert_eq!(next.store_pressure_memo.lock().unwrap().walks, 0, "a 30-minute-old walk rewalked");
    // Past WALK_TRUSTED it walks again, once.
    aged(WALK_TRUSTED + std::time::Duration::from_secs(1));
    assert!(check(next.clone()).await.is_none());
    assert!(check(next.clone()).await.is_none());
    assert_eq!(next.store_pressure_memo.lock().unwrap().walks, 1);
    next.shutdown_all().await;
    let _ = std::fs::remove_dir_all(&root);
}

/// A kept walk dated after now (the wall clock set back since it was saved) is dropped: taken as
/// made now, it would bound the store for a whole hour more (cmux#85724 review).
#[test]
fn a_kept_walk_from_the_future_is_dropped() {
    use super::store_pressure::PressureClock;
    let now = std::time::Instant::now();
    let now_ms = 1_800_000_000_000u64;
    let walk = |at_ms: u64| json!({"walk": {"atMs": at_ms, "bytes": 7, "freeBytes": 9}});
    let past = PressureClock::restored(&walk(now_ms - 60_000), now, now_ms);
    let (at, bytes, free) = past.walk.expect("a walk a minute old is kept");
    assert_eq!((bytes, free), (7, 9));
    assert!(now.saturating_duration_since(at) >= std::time::Duration::from_secs(59));
    assert!(PressureClock::restored(&walk(now_ms + 60_000), now, now_ms).walk.is_none());
    assert!(PressureClock::restored(&json!({"walk": {"atMs": 1}}), now, now_ms).walk.is_none());
}
