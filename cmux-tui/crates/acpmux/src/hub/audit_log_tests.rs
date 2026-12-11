use super::*;

fn dir(tag: &str) -> PathBuf {
    let d = std::env::temp_dir().join(format!("acpmux-audit-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    d
}

fn entry(session: &str, at: u64) -> Value {
    json!({"at": at, "sessionId": session, "harness": "claude", "vendor": "anthropic",
           "kind": "approval", "permissionId": format!("p-{at}"), "ask": "Run: ls",
           "decision": {"optionId": "allow", "kind": "allow"},
           "answeredBy": {"person": true}})
}

#[test]
fn entries_chain_and_verify() {
    let log = AuditLog::open(None);
    for at in 1..=3 {
        log.record(entry("s1", at));
    }
    let all = log.all().unwrap();
    assert_eq!(all.len(), 3);
    assert_eq!(all[0]["prevHash"], GENESIS);
    assert_eq!(all[1]["prevHash"], all[0]["hash"]);
    assert_eq!(all[2]["seq"], 3);
    assert_eq!(all[2]["v"], VERSION);
    assert_eq!(verify(&all), json!({"ok": true, "entries": 3}));
}

#[test]
fn verify_names_the_first_broken_link() {
    let log = AuditLog::open(None);
    for at in 1..=4 {
        log.record(entry("s1", at));
    }
    let mut all = log.all().unwrap();
    all[1]["ask"] = json!("Run: rm -rf /");
    let v = verify(&all);
    assert_eq!(v["ok"], false, "{v}");
    assert_eq!(v["brokenAt"], 2, "{v}");
    assert_eq!(v["reason"], "hash", "{v}");
    let mut dropped = log.all().unwrap();
    dropped.remove(2);
    let v = verify(&dropped);
    assert_eq!((v["brokenAt"].clone(), v["reason"].clone()), (json!(4), json!("seq")), "{v}");
}

#[test]
fn the_hash_ignores_key_order() {
    let a = json!({"b": 1, "a": {"y": 2, "x": [3, {"q": 1, "p": 2}]}});
    let b = json!({"a": {"x": [3, {"p": 2, "q": 1}], "y": 2}, "b": 1});
    assert_eq!(entry_hash(GENESIS, &a), entry_hash(GENESIS, &b));
    assert_ne!(entry_hash(GENESIS, &a), entry_hash("1", &a));
}

#[test]
fn a_restart_continues_the_chain_and_appends_only() {
    let d = dir("restart");
    {
        let log = AuditLog::open(Some(d.clone()));
        log.record(entry("s1", 1));
        log.record(json!({"at": 2, "sessionId": "s1", "kind": "review",
                          "prUrl": "https://github.com/o/r/pull/1", "ask": "Review",
                          "decision": {"kind": "accept"}, "answeredBy": {"person": true}}));
        log.flush();
    }
    let before = std::fs::read_to_string(d.join(FILE)).unwrap();
    let log = AuditLog::open(Some(d.clone()));
    log.record(entry("s2", 3));
    let all = log.all().unwrap();
    assert_eq!(all.len(), 3);
    assert_eq!(all[2]["seq"], 3);
    assert_eq!(all[2]["prevHash"], all[1]["hash"]);
    assert_eq!(verify(&all)["ok"], true);
    // The verdict a log read back still keeps its pull request out of the queue.
    assert!(log.reviewed("s1", "https://github.com/o/r/pull/1"));
    // Keyed by session: the same URL another session printed still waits for its verdict.
    assert!(!log.reviewed("s2", "https://github.com/o/r/pull/1"));
    let after = std::fs::read_to_string(d.join(FILE)).unwrap();
    assert!(after.starts_with(&before), "the file was rewritten");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(d.join(FILE)).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn a_page_filters_and_continues_from_its_cursor() {
    let log = AuditLog::open(None);
    for at in 1..=5 {
        log.record(entry(if at % 2 == 0 { "even" } else { "odd" }, at * 10));
    }
    let q = Query { limit: 2, ..Default::default() };
    let first = log.page(&q).unwrap();
    assert_eq!(first["entries"].as_array().unwrap().len(), 2);
    assert_eq!(first["next"], 2);
    let second = log.page(&Query { cursor: Some(2), ..q.clone() }).unwrap();
    assert_eq!(second["entries"][0]["seq"], 3);
    let odd = log
        .page(&Query {
            session_id: Some("odd".into()),
            since: Some(20),
            limit: 10,
            verify: true,
            ..Default::default()
        })
        .unwrap();
    let seqs: Vec<_> =
        odd["entries"].as_array().unwrap().iter().map(|e| e["seq"].clone()).collect();
    assert_eq!(seqs, vec![json!(3), json!(5)]);
    assert_eq!(odd.get("next"), None);
    assert_eq!(odd["verify"]["ok"], true);
    assert!(Query::from_params(&json!({"since": "x"})).is_err());
    assert_eq!(odd["writeErrors"], 0);
}

#[test]
fn an_entry_that_cannot_be_written_fails_its_verdict_and_is_counted() {
    // The audit folder's path is a file: no line can be written under it.
    let d = dir("unwritable");
    std::fs::write(&d, b"not a folder").unwrap();
    let log = AuditLog::open(Some(d.clone()));
    let verdict = json!({"at": 1, "sessionId": "s1", "kind": "review",
                         "prUrl": "https://github.com/o/r/pull/1", "ask": "Review",
                         "decision": {"kind": "accept"}, "answeredBy": {"person": true}});
    assert!(log.record_durable(verdict).is_err());
    assert!(!log.reviewed("s1", "https://github.com/o/r/pull/1"));
    log.record(entry("s1", 2));
    log.flush();
    assert_eq!(log.write_errors(), 2);
    let _ = std::fs::remove_file(&d);
}

#[tokio::test]
async fn a_purge_leaves_nothing_of_the_session_and_a_chain_that_verifies() {
    let d = dir("purge");
    let url = "https://github.com/o/r/pull/4";
    {
        let log = AuditLog::open(Some(d.clone()));
        log.record(entry("keep", 1));
        let mut secret = entry("gone-incognito", 2);
        secret["ask"] = json!("Run: cat private-plans.txt");
        log.record(secret);
        log.record_durable(json!({"at": 3, "sessionId": "gone-incognito", "kind": "review",
                                  "prUrl": url, "ask": "Review", "decision": {"kind": "accept"},
                                  "answeredBy": {"person": true}}))
            .unwrap();
        log.record(entry("keep", 4));
        assert_eq!(log.purge("gone-incognito").unwrap().await.unwrap(), Ok(2));
        assert!(!log.reviewed("gone-incognito", url));
        // The chain goes on from the rewritten head.
        log.record(entry("keep", 5));
        log.flush();
    }
    let text = std::fs::read_to_string(d.join(FILE)).unwrap();
    for needle in ["gone-incognito", "private-plans", url] {
        assert!(!text.contains(needle), "{needle} survived the purge");
    }
    // After a restart: nothing of it, and the chain verifies.
    let log = AuditLog::open(Some(d.clone()));
    let all = log.all().unwrap();
    assert_eq!(all.len(), 3);
    assert_eq!(all[2]["seq"], 3);
    assert_eq!(verify(&all)["ok"], true, "{}", verify(&all));
    let page = log
        .page(&Query { session_id: Some("gone-incognito".into()), limit: 10, ..Default::default() })
        .unwrap();
    assert_eq!(page["entries"], json!([]));
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(d.join(FILE)).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }
    let _ = std::fs::remove_dir_all(&d);
}

/// An entry given while the purge waits in the queue is written, then goes with the rest; one
/// given after the purge started (a verdict that passed the hub's check before) is refused.
#[tokio::test]
async fn an_entry_after_the_purge_started_is_refused_and_one_before_goes_with_it() {
    let d = dir("fence");
    let log = AuditLog::open(Some(d.clone()));
    log.record(entry("gone", 1));
    let (held_tx, held) = mpsc::channel();
    let (release, release_rx) = mpsc::channel::<()>();
    log.send(Msg::Hold(held_tx, release_rx)).unwrap();
    held.recv_timeout(Duration::from_secs(10))
        .unwrap_or_else(|e| panic!("the writer did not reach its hold: {e}"));
    let purge = log.purge("gone").unwrap();
    let waiting = log.record_durable(json!({"at": 2, "sessionId": "gone", "kind": "review",
                                            "prUrl": "https://github.com/o/r/pull/5",
                                            "ask": "Review", "decision": {"kind": "accept"},
                                            "answeredBy": {"person": true}}));
    assert!(waiting.is_ok(), "{waiting:?}");
    drop(release);
    assert_eq!(purge.await.unwrap(), Ok(2));
    assert!(!log.reviewed("gone", "https://github.com/o/r/pull/5"));
    let late = log.record_durable(json!({"at": 3, "sessionId": "gone", "kind": "review",
                                         "prUrl": "https://github.com/o/r/pull/6",
                                         "ask": "Review", "decision": {"kind": "accept"},
                                         "answeredBy": {"person": true}}));
    assert!(late.is_err());
    log.record(entry("gone", 3));
    log.record(entry("kept", 4));
    let all = log.all().unwrap();
    let sessions: Vec<_> = all.iter().map(|e| e["sessionId"].clone()).collect();
    assert_eq!(sessions, vec![json!("kept")]);
    assert_eq!(log.write_errors(), 0, "a refused entry of a purged chat is no write error");
    let _ = std::fs::remove_dir_all(&d);
}

/// The fence lasts until a chat takes the purged id again, not until a restart: a chat
/// recreated under it (a trigger's fixed id) has its answers logged. What the purged chat
/// sent before the new one was created is still refused.
#[tokio::test]
async fn a_chat_recreated_under_a_purged_id_is_logged_again() {
    let d = dir("reopen");
    let log = AuditLog::open(Some(d.clone()));
    log.record(entry("same", 1));
    assert_eq!(log.purge("same").unwrap().await.unwrap(), Ok(1));
    log.record(entry("same", 2));
    // The purged chat's verdict, built before the purge and sent after the new chat took
    // the id: its own flag says it is the old chat's, so the lifted fence does not admit it.
    let old_chat = Arc::new(AtomicBool::new(true));
    log.reopen("same");
    let late = log.record_durable_of(
        json!({"at": 2, "sessionId": "same", "kind": "review",
               "prUrl": "https://github.com/o/r/pull/5", "ask": "Review",
               "decision": {"kind": "accept"}, "answeredBy": {"person": true}}),
        Some(old_chat),
    );
    assert!(late.is_err(), "{late:?}");
    assert!(!log.reviewed("same", "https://github.com/o/r/pull/5"));
    log.record_of(entry("same", 3), Some(Arc::new(AtomicBool::new(false))));
    let written = log.record_durable(json!({"at": 4, "sessionId": "same", "kind": "review",
                                            "prUrl": "https://github.com/o/r/pull/6",
                                            "ask": "Review", "decision": {"kind": "accept"},
                                            "answeredBy": {"person": true}}));
    assert!(written.is_ok(), "{written:?}");
    let all = log.all().unwrap();
    let ats: Vec<_> = all.iter().map(|e| e["at"].clone()).collect();
    assert_eq!(ats, vec![json!(3), json!(4)]);
    assert!(log.reviewed("same", "https://github.com/o/r/pull/6"));
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn a_torn_tail_is_cut_at_open_and_the_chain_goes_on() {
    let d = dir("torn");
    {
        let log = AuditLog::open(Some(d.clone()));
        log.record(entry("s1", 1));
        log.record(entry("s1", 2));
        log.flush();
    }
    let path = d.join(FILE);
    let whole = std::fs::read(&path).unwrap();
    let mut torn = whole.clone();
    torn.extend_from_slice(br#"{"at":3,"sessionId":"s1","ask":"half"#);
    std::fs::write(&path, &torn).unwrap();
    let log = AuditLog::open(Some(d.clone()));
    assert_eq!(std::fs::read(&path).unwrap(), whole, "the torn tail was cut");
    log.record(entry("s1", 4));
    let all = log.all().unwrap();
    assert_eq!(all.len(), 3);
    assert_eq!(all[2]["seq"], 3, "no sequence number repeats");
    assert_eq!(verify(&all)["ok"], true, "{}", verify(&all));
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn a_purge_drops_lines_that_are_not_entries() {
    let d = dir("purge-malformed");
    {
        let log = AuditLog::open(Some(d.clone()));
        log.record(entry("gone", 1));
        log.record(entry("kept", 2));
        log.flush();
    }
    let path = d.join(FILE);
    let mut text = std::fs::read_to_string(&path).unwrap();
    text.push_str("not json: gone private-plans\n");
    std::fs::write(&path, text).unwrap();
    let log = AuditLog::open(Some(d.clone()));
    assert_eq!(log.purge("gone").unwrap().await.unwrap(), Ok(1));
    let after = std::fs::read_to_string(&path).unwrap();
    assert!(!after.contains("private-plans"));
    assert_eq!(verify(&log.all().unwrap())["ok"], true);
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn close_writes_what_was_sent_before_it_returns() {
    let d = dir("close");
    let log = AuditLog::open(Some(d.clone()));
    for at in 1..=50 {
        log.record(entry("s1", at));
    }
    assert!(log.close(Duration::from_secs(10)));
    let lines = std::fs::read_to_string(d.join(FILE)).unwrap().lines().count();
    assert_eq!(lines, 50);
    assert_eq!(log.write_errors(), 0);
    log.record(entry("s1", 51));
    assert_eq!(log.write_errors(), 1, "a record after close is counted, not lost silently");
    assert!(log.close(Duration::from_secs(1)));
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn open_knows_the_written_verdicts_before_it_returns() {
    let d = dir("ready");
    let url = "https://github.com/o/r/pull/3";
    AuditLog::open(Some(d.clone()))
        .record_durable(json!({"at": 1, "sessionId": "s1", "kind": "review", "prUrl": url,
                               "ask": "Review", "decision": {"kind": "accept"},
                               "answeredBy": {"person": true}}))
        .unwrap();
    // No flush or wait: the first read after open already knows the verdict.
    assert!(AuditLog::open(Some(d.clone())).reviewed("s1", url));
    let _ = std::fs::remove_dir_all(&d);
}

#[cfg(unix)]
#[test]
fn a_planted_link_is_refused_and_what_it_names_is_untouched() {
    let d = dir("link");
    std::fs::create_dir_all(&d).unwrap();
    let target = d.join("elsewhere");
    std::fs::write(&target, b"{\"secret\":1}\n").unwrap();
    std::os::unix::fs::symlink(&target, d.join(FILE)).unwrap();
    let log = AuditLog::open(Some(d.clone()));
    assert!(log.all().is_err(), "a linked log is not read");
    let verdict = json!({"at": 1, "sessionId": "s1", "kind": "review",
                         "prUrl": "https://github.com/o/r/pull/1", "ask": "Review",
                         "decision": {"kind": "accept"}, "answeredBy": {"person": true}});
    assert!(log.record_durable(verdict).is_err(), "nothing is written through the link");
    assert_eq!(std::fs::read(&target).unwrap(), b"{\"secret\":1}\n");
    let _ = std::fs::remove_dir_all(&d);
}

#[cfg(unix)]
#[tokio::test]
async fn a_purge_replaces_a_planted_tmp_link_without_writing_through_it() {
    let d = dir("tmplink");
    let log = AuditLog::open(Some(d.clone()));
    log.record(entry("s1", 1));
    log.record(entry("s2", 2));
    log.flush();
    let target = d.join("elsewhere");
    std::fs::write(&target, b"keep").unwrap();
    std::os::unix::fs::symlink(&target, d.join(FILE).with_extension("jsonl.tmp")).unwrap();
    assert_eq!(log.purge("s1").unwrap().await.unwrap(), Ok(1));
    assert_eq!(std::fs::read(&target).unwrap(), b"keep");
    let meta = std::fs::symlink_metadata(d.join(FILE)).unwrap();
    assert!(meta.file_type().is_file());
    assert_eq!(log.all().unwrap().len(), 1);
    let _ = std::fs::remove_dir_all(&d);
}

#[cfg(unix)]
#[test]
fn a_linked_audit_folder_is_refused_and_its_target_left_alone() {
    let d = dir("dirlink");
    let target = d.join("elsewhere");
    std::fs::create_dir_all(&target).unwrap();
    // A torn tail in the folder the link names: a repair through the link would cut it.
    std::fs::write(target.join(FILE), b"{\"seq\":1}\ntorn").unwrap();
    let linked = d.join("audit");
    std::os::unix::fs::symlink(&target, &linked).unwrap();
    let log = AuditLog::open(Some(linked.clone()));
    assert!(log.all().is_err(), "a linked folder is not read");
    log.record(entry("s1", 1));
    log.flush();
    assert_eq!(log.write_errors(), 1, "nothing is written through the link");
    assert_eq!(std::fs::read(target.join(FILE)).unwrap(), b"{\"seq\":1}\ntorn");
    let _ = std::fs::remove_dir_all(&d);
}

#[tokio::test]
async fn a_failed_purge_unfences_the_session_and_keeps_its_entries() {
    let d = dir("failpurge");
    let log = AuditLog::open(Some(d.clone()));
    log.record(entry("s1", 1));
    log.flush();
    log.fail_purges(true);
    assert!(log.purge_within("s1", Duration::from_secs(5)).await.is_err());
    log.record(entry("s1", 2));
    let all = log.all().unwrap();
    assert_eq!(all.len(), 2, "the chat's entries stay and it still records: {all:?}");
    assert_eq!(verify(&all)["ok"], true);
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn a_purge_given_up_on_never_runs() {
    let d = dir("cancel");
    let log = AuditLog::open(Some(d.clone()));
    log.record(entry("s1", 1));
    let (done, mut rx) = tokio::sync::oneshot::channel();
    let state = Arc::new(AtomicU8::new(CANCELLED));
    log.send(Msg::Purge("s1".into(), done, state, 0)).unwrap();
    log.record(entry("s1", 2));
    log.flush();
    assert!(rx.try_recv().is_err(), "a withdrawn purge gets no answer");
    let all = log.all().unwrap();
    let ats: Vec<_> = all.iter().map(|e| e["at"].clone()).collect();
    assert_eq!(ats, vec![json!(1), json!(2)]);
    let _ = std::fs::remove_dir_all(&d);
}

/// What a `kill -9` right after a record keeps: the audit thread is held before the records,
/// so it runs nothing of them, and a fresh read of the file, as the next daemon's open does,
/// already has both entries, chained. A record that only queued its line for the thread
/// fails this.
#[test]
fn a_record_is_in_the_file_when_it_returns_before_the_thread_runs() {
    let d = dir("kill");
    let log = AuditLog::open(Some(d.clone()));
    let (held_tx, held) = mpsc::channel();
    let (release, release_rx) = mpsc::channel::<()>();
    log.send(Msg::Hold(held_tx, release_rx)).unwrap();
    held.recv_timeout(Duration::from_secs(10))
        .unwrap_or_else(|e| panic!("the writer did not reach its hold: {e}"));
    log.record(entry("s1", 1));
    log.record(entry("s2", 2));
    let on_disk = read_lines(&d.join(FILE)).unwrap();
    let ats: Vec<_> = on_disk.iter().map(|e| e["at"].clone()).collect();
    assert_eq!(ats, vec![json!(1), json!(2)], "a record returned before its line was written");
    assert_eq!(verify(&on_disk), json!({"ok": true, "entries": 2}));
    drop(release);
    drop(log);
    // The next daemon continues the chain from them.
    let next = AuditLog::open(Some(d.clone()));
    next.record(entry("s1", 3));
    let all = next.all().unwrap();
    assert_eq!(all[2]["seq"], 3);
    assert_eq!(verify(&all)["ok"], true, "{}", verify(&all));
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn records_from_many_threads_keep_one_chain() {
    let d = dir("threads");
    let log = Arc::new(AuditLog::open(Some(d.clone())));
    let (threads, each) = (8u64, 200u64);
    let workers: Vec<_> = (0..threads)
        .map(|t| {
            let log = log.clone();
            std::thread::spawn(move || {
                for i in 0..each {
                    log.record(entry(&format!("s{t}"), t * each + i));
                }
            })
        })
        .collect();
    for w in workers {
        w.join().unwrap();
    }
    let all = read_lines(&d.join(FILE)).unwrap();
    assert_eq!(all.len() as u64, threads * each);
    assert_eq!(verify(&all)["ok"], true, "{}", verify(&all));
    let mut ats: Vec<u64> = all.iter().map(|e| e["at"].as_u64().unwrap()).collect();
    ats.sort_unstable();
    assert_eq!(ats, (0..threads * each).collect::<Vec<_>>(), "an entry is missing or twice");
    assert_eq!(log.write_errors(), 0);
    let _ = std::fs::remove_dir_all(&d);
}

/// Records keep coming while a purge reads and rewrites the file: every one of them is in
/// the rewritten file, after the kept ones, and the chain verifies. At least one run (of a
/// bounded number) has a line written after the purge's snapshot, copied by its last step.
#[tokio::test]
async fn a_purge_racing_records_loses_none_of_them() {
    let mut copied = 0;
    for attempt in 0..20 {
        copied = purge_racing_records(attempt).await;
        if copied > 0 {
            break;
        }
    }
    assert!(copied > 0, "no record landed after the purge's snapshot in 20 runs");
}

/// One run of [`a_purge_racing_records_loses_none_of_them`]: the lines the purge copied
/// from after its snapshot.
async fn purge_racing_records(attempt: u32) -> u64 {
    let d = dir(&format!("purge-race-{attempt}"));
    let log = Arc::new(AuditLog::open(Some(d.clone())));
    // Enough of the purged chat that the rewrite takes a while.
    for at in 0..5_000 {
        log.record(entry(if at % 2 == 0 { "gone" } else { "keep" }, at));
    }
    let stop = Arc::new(AtomicBool::new(false));
    let writers: Vec<_> = (0..4u64)
        .map(|t| {
            let (log, stop) = (log.clone(), stop.clone());
            std::thread::spawn(move || {
                let mut n = 0u64;
                while !stop.load(Ordering::SeqCst) || n < 50 {
                    log.record(entry(&format!("late{t}"), 1_000_000 * (t + 1) + n));
                    n += 1;
                }
                n
            })
        })
        .collect();
    let purged = log.purge("gone").unwrap().await.unwrap();
    stop.store(true, Ordering::SeqCst);
    let late: u64 = writers.into_iter().map(|w| w.join().unwrap()).sum();
    assert_eq!(purged, Ok(2_500));
    let all = log.all().unwrap();
    assert_eq!(verify(&all)["ok"], true, "{}", verify(&all));
    let of = |s: &str| all.iter().filter(|e| e["sessionId"] == s).count() as u64;
    assert_eq!(of("gone"), 0);
    assert_eq!(of("keep"), 2_500);
    let late_kept: u64 = (0..4).map(|t| of(&format!("late{t}"))).sum();
    assert_eq!(late_kept, late, "a record written during the purge was lost");
    // Each thread's records stay in the order they were written.
    for t in 0..4u64 {
        let ats: Vec<u64> = all
            .iter()
            .filter(|e| e["sessionId"] == format!("late{t}").as_str())
            .map(|e| e["at"].as_u64().unwrap())
            .collect();
        assert!(ats.windows(2).all(|w| w[0] < w[1]), "late{t} out of order");
    }
    assert_eq!(log.write_errors(), 0);
    let copied = log.late_copied();
    let _ = std::fs::remove_dir_all(&d);
    copied
}

/// A purge that waits in the queue, then is given up on or fails, refuses no record of its
/// session meanwhile: every one is in the file after it.
#[tokio::test]
async fn a_purge_that_did_not_run_or_failed_refused_nothing() {
    let d = dir("purge-wait");
    let log = AuditLog::open(Some(d.clone()));
    let (held_tx, held) = mpsc::channel();
    let (release, release_rx) = mpsc::channel::<()>();
    log.send(Msg::Hold(held_tx, release_rx)).unwrap();
    held.recv_timeout(Duration::from_secs(10))
        .unwrap_or_else(|e| panic!("the writer did not reach its hold: {e}"));
    // Queued behind the held thread, recorded while it waits, then given up on. The record
    // yields first, so it runs after the purge was sent whichever future is polled first.
    let (given_up, ()) = tokio::join!(log.purge_within("s1", Duration::from_millis(200)), async {
        tokio::task::yield_now().await;
        log.record(entry("s1", 1));
    });
    assert!(given_up.is_err());
    log.record(entry("s1", 2));
    drop(release);
    log.fail_purges(true);
    let (held_tx, held) = mpsc::channel();
    let (release, release_rx) = mpsc::channel::<()>();
    log.send(Msg::Hold(held_tx, release_rx)).unwrap();
    held.recv_timeout(Duration::from_secs(10))
        .unwrap_or_else(|e| panic!("the writer did not reach its hold: {e}"));
    // Queued, then fails.
    let failed = log.purge("s1").unwrap();
    log.record(entry("s1", 3));
    drop(release);
    assert!(failed.await.unwrap().is_err());
    log.record(entry("s1", 4));
    let all = log.all().unwrap();
    let ats: Vec<_> = all.iter().map(|e| e["at"].clone()).collect();
    assert_eq!(ats, vec![json!(1), json!(2), json!(3), json!(4)]);
    assert_eq!(log.write_errors(), 0);
    let _ = std::fs::remove_dir_all(&d);
}

/// A chat recreated under an id whose purge still waits in the queue: the purge removes
/// what was written before it starts and leaves the id writable after it.
#[tokio::test]
async fn a_reopen_while_a_purge_waits_leaves_the_id_writable() {
    let d = dir("purge-reopen");
    let log = AuditLog::open(Some(d.clone()));
    log.record(entry("same", 1));
    let (held_tx, held) = mpsc::channel();
    let (release, release_rx) = mpsc::channel::<()>();
    log.send(Msg::Hold(held_tx, release_rx)).unwrap();
    held.recv_timeout(Duration::from_secs(10))
        .unwrap_or_else(|e| panic!("the writer did not reach its hold: {e}"));
    let purge = log.purge("same").unwrap();
    log.reopen("same");
    drop(release);
    assert_eq!(purge.await.unwrap(), Ok(1));
    log.record(entry("same", 2));
    let all = log.all().unwrap();
    let ats: Vec<_> = all.iter().map(|e| e["at"].clone()).collect();
    assert_eq!(ats, vec![json!(2)]);
    let _ = std::fs::remove_dir_all(&d);
}

/// A verdict whose sync fails is cut off again while its line is the file's last, and the
/// chain goes on from the entry before it.
#[test]
fn an_unsynced_verdict_is_cut_while_it_is_the_last_line() {
    let d = dir("unwrite");
    let log = AuditLog::open(Some(d.clone()));
    log.record(entry("s1", 1));
    let before = std::fs::read(d.join(FILE)).unwrap();
    let w = log.inner.write(entry("s1", 2), None).ok().unwrap();
    assert!(log.inner.unwrite(&w));
    assert_eq!(std::fs::read(d.join(FILE)).unwrap(), before);
    let w = log.inner.write(entry("s1", 3), None).ok().unwrap();
    log.record(entry("s1", 4));
    assert!(!log.inner.unwrite(&w), "a line followed by another stays");
    let all = log.all().unwrap();
    let ats: Vec<_> = all.iter().map(|e| e["at"].clone()).collect();
    assert_eq!(ats, vec![json!(1), json!(3), json!(4)]);
    assert_eq!(verify(&all)["ok"], true, "{}", verify(&all));
    let _ = std::fs::remove_dir_all(&d);
}

#[test]
fn a_durable_record_answers_with_the_entry_as_written() {
    let d = dir("durable");
    let log = AuditLog::open(Some(d.clone()));
    let written = log
        .record_durable(json!({"at": 1, "sessionId": "s1", "kind": "review",
                               "prUrl": "https://github.com/o/r/pull/2", "ask": "Review",
                               "decision": {"kind": "changes"},
                               "answeredBy": {"person": true}}))
        .unwrap();
    assert_eq!(written["seq"], 1);
    assert_eq!(written["prevHash"], GENESIS);
    assert!(log.reviewed("s1", "https://github.com/o/r/pull/2"));
    let on_disk = std::fs::read_to_string(d.join(FILE)).unwrap();
    assert!(on_disk.contains(written["hash"].as_str().unwrap()));
    assert_eq!(log.write_errors(), 0);
    let _ = std::fs::remove_dir_all(&d);
}
