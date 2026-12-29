#![cfg(acpmux_tests_hub)]
use super::*;

struct FailingPromptStopStore {
    inner: Box<dyn crate::store::Store>,
    failure: Arc<std::sync::atomic::AtomicU8>,
}

impl crate::store::StoreOps for FailingPromptStopStore {}
impl crate::store::Store for FailingPromptStopStore {
    fn list(&self) -> anyhow::Result<Vec<crate::store::SessionMeta>> {
        self.inner.list()
    }
    fn load(&self, id: &str) -> anyhow::Result<Option<crate::store::SessionMeta>> {
        self.inner.load(id)
    }
    fn save(&self, meta: &crate::store::SessionMeta) -> anyhow::Result<()> {
        self.inner.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> anyhow::Result<()> {
        anyhow::ensure!(
            record.kind != "prompt_stop_requested"
                || self.failure.load(std::sync::atomic::Ordering::SeqCst) != 1,
            "injected prompt stop append failure"
        );
        self.inner.append(id, record)
    }
    fn flush_session(&self, id: &str) -> anyhow::Result<()> {
        anyhow::ensure!(
            self.failure.load(std::sync::atomic::Ordering::SeqCst) != 2,
            "injected prompt stop flush failure"
        );
        self.inner.flush_session(id)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
        self.inner.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> anyhow::Result<()> {
        self.inner.delete(id)
    }
}

#[test]
fn exact_prompt_stop_reports_failed_persistence_and_retries_before_acknowledging() {
    use std::sync::atomic::{AtomicU8, Ordering};
    for failed_operation in [1, 2] {
        let mut config = crate::config::Config::default();
        config.store.mode = crate::config::StoreMode::Memory;
        let inner = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
        let failure = Arc::new(AtomicU8::new(failed_operation));
        let store = FailingPromptStopStore { inner, failure: failure.clone() };
        let meta = serde_json::from_value(json!({
            "schema":crate::store::META_SCHEMA,"id":"failed-stop","name":"Failed stop",
            "harness":"fake","cwd":"/tmp","status":"closed","createdAt":1,"updatedAt":1
        }))
        .unwrap();
        crate::store::Store::save(&store, &meta).unwrap();
        let hub = Hub::new(config, Box::new(store));
        let session = hub.resolve("failed-stop").unwrap();
        session.auto_resume.lock().replace(Mark::Ending("workflow-turn".into()));
        for _ in 0..2 {
            assert!(
                hub.stop_prompt_retry(&session, "workflow").is_err(),
                "stop acknowledged despite failing persistence operation {failed_operation}"
            );
            assert!(matches!(session.auto_resume.lock().as_ref(),
                    Some(Mark::Ending(turn)) if turn == "workflow-turn"));
        }
        failure.store(0, Ordering::SeqCst);
        hub.stop_prompt_retry(&session, "workflow").unwrap();
        hub.clear_prompt_stop_cache_for_test(&session);
        let turn = TurnInfo::prompted(
            "workflow",
            "late retry",
            "retry-turn",
            "workflow~resume-1",
            Control::Local,
        );
        assert!(
            hub.start_turn(&session, None, None, false, false, turn).is_err(),
            "the acknowledged stop was not recovered from its journal"
        );
    }
}

/// A chat's stop set is read from its journal with the retry mark free: every row of the chat
/// takes the mark (`retry_row`), so a scan under it, waiting on a busy store, once held 43
/// runtime workers until the daemon exited for a fresh start (2026-12-08).
#[test]
fn stop_set_loads_before_the_retry_mark_is_taken() {
    let (hub, session) = retry_chat();
    hub.clear_prompt_stop_cache_for_test(&session);
    let (saw, seen) = std::sync::mpsc::channel();
    hub.on_stop_scan_for_test(&session, saw);
    let turn = TurnInfo::prompted("person", "hi", "first-turn", "first-prompt", Control::Local);
    let _ = hub.start_turn(&session, None, None, false, false, turn);
    assert_eq!(seen.try_recv(), Ok(true), "start_turn scanned the stop set under the retry mark");

    let (hub, session) = retry_chat();
    hub.clear_prompt_stop_cache_for_test(&session);
    let (saw, seen) = std::sync::mpsc::channel();
    hub.on_stop_scan_for_test(&session, saw);
    let _ = hub.stop_prompt_retry(&session, "some-prompt");
    assert_eq!(seen.try_recv(), Ok(true), "a Stop scanned the stop set under the retry mark");
}

fn retry_chat() -> (Arc<Hub>, Arc<Session>) {
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta=serde_json::from_value(json!({"schema":crate::store::META_SCHEMA,"id":"retry-child",
            "name":"Retry child","harness":"fake","cwd":"/tmp","status":"closed","createdAt":1,"updatedAt":1})).unwrap();
    store.save(&meta).unwrap();
    let hub = Hub::new(config, store);
    let session = hub.resolve("retry-child").unwrap();
    (hub, session)
}

async fn live_retry_chat() -> (Arc<Hub>, Arc<Session>) {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut config: crate::config::Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    config.store.mode = crate::config::StoreMode::Memory;
    config.profile_sources = crate::config::ProfileSources::none();
    let store = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
    let hub = Hub::new(config, store);
    let session = hub
        .new_session(crate::hub::NewRequest {
            cwd: Some(std::env::temp_dir()),
            ..crate::hub::NewRequest::default()
        })
        .await
        .unwrap();
    hub.prompt(&session, vec![json!({"type": "text", "text": "hello"})], "test", false)
        .await
        .unwrap();
    (hub, session)
}

#[tokio::test]
async fn a_continuation_overtaken_during_admission_never_joins_the_queue() {
    for during_probe in [true, false] {
        let (hub, session) = live_retry_chat().await;
        session.meta.lock().unwrap().last_turn = Some(
            json!({
                "turnId": "cut", "promptId": "original", "status": "failed",
            })
            .into(),
        );
        hub.set_waiting_for_test(&session, "cut", RetryReason::Transport);
        let fired = hub.fire_pending(&session, "cut").unwrap();
        let turn_lock = session.turn_lock.lock().await;
        let child_lock = if during_probe { Some(session.child.lock().await) } else { None };
        let (accepted, mut receipt) = tokio::sync::oneshot::channel();
        let mut continuation = Box::pin(hub.run_prompt(
            &session,
            vec![json!({"type": "text", "text": "continue"})],
            "test",
            false,
            crate::hub::PromptOptions {
                after_turn: Some("cut".into()),
                fired: Some(fired),
                prompt_id: Some("late-continuation".into()),
                on_accepted: Some(Box::new(move |v| {
                    let _ = accepted.send(v);
                })),
                ..Default::default()
            },
        ));
        let config_lock = if during_probe {
            assert!(futures_util::poll!(&mut continuation).is_pending());
            assert_eq!(session.queued(), 0);
            // Admission must recheck the cut before it enters queue_slot, whose first step
            // needs a config read. Keep that read blocked until the continuation refuses.
            Some(hub.config.write().await)
        } else {
            // timeout: a test's hang bound; it fails the case instead of hanging the suite.
            tokio::time::timeout(std::time::Duration::from_secs(10), async {
                loop {
                    assert!(futures_util::poll!(&mut continuation).is_pending());
                    if session.queued() == 1 {
                        break;
                    }
                    tokio::task::yield_now().await;
                }
            })
            .await
            .expect("the continuation never reserved its queue slot");
            None
        };

        let newer = TurnInfo::prompted("test", "person", "newer", "newer-prompt", Control::Local);
        hub.start_turn(&session, None, None, false, false, newer).unwrap();
        drop(child_lock);
        drop(turn_lock);

        // timeout: a test's hang bound; it fails the case instead of hanging the suite.
        let error = tokio::time::timeout(std::time::Duration::from_secs(10), async {
            tokio::select! {
                biased;
                receipt = &mut receipt => {
                    match receipt {
                        Ok(receipt) => panic!("the stale continuation was accepted: {receipt}"),
                        Err(_) => continuation.await.unwrap_err(),
                    }
                },
                result = &mut continuation => {
                    assert!(receipt.try_recv().is_err(), "the stale continuation was accepted");
                    result.unwrap_err()
                },
            }
        })
        .await
        .expect("the stale continuation waited behind the newer turn");
        drop(config_lock);
        assert_eq!(error.data.as_ref().unwrap()["reason"], "auto_resume.superseded");
        assert_eq!(session.queued(), 0);
        assert!(
            hub.events(&session.id, 0, 10_000)
                .unwrap()
                .iter()
                .all(|r| r.kind != "queued" || r.msg["promptId"] != "late-continuation")
        );
        hub.take_turn(&session, "newer", None);
        hub.clear_fired(&session, "cut", fired);
        hub.shutdown_all().await;
    }
}

#[tokio::test]
async fn automatic_restart_retry_waits_for_background_work_before_hibernating_the_old_route() {
    let (hub, session) = live_retry_chat().await;
    let old = session.child.lock().await.clone().expect("live fake child");
    hub.respawn_when_quiet_required(&session);
    session.meta.lock().unwrap().last_turn = Some(
        json!({
            "turnId": "retry-turn",
            "promptId": "retry-root",
            "status": "failed",
            "errorText": "HTTP 503",
        })
        .into(),
    );
    *session.work_below_since.lock().unwrap() = 1;
    let waiting_hub = hub.clone();
    let waiting_session = session.clone();
    let fired_gen = session.auto_resume.next_generation();
    session.auto_resume.lock().replace(Mark::Firing("retry-turn".into(), fired_gen));
    let waiting = tokio::spawn(async move {
        waiting_hub.prepare_retry_handoff(&waiting_session, "retry-turn", false, fired_gen).await
    });
    tokio::time::sleep(std::time::Duration::from_millis(150)).await;
    assert!(
        std::sync::Arc::ptr_eq(&old, session.child.lock().await.as_ref().unwrap()),
        "marked retry ended the old route while background work was still recorded"
    );
    *session.work_below_since.lock().unwrap() = 0;
    assert!(
        // timeout: a test's hang bound; it fails the case instead of hanging the suite.
        tokio::time::timeout(Duration::from_secs(10), waiting).await.unwrap().unwrap(),
        "handoff did not complete after background work ended"
    );
    assert!(session.child.lock().await.is_none(), "old route was not hibernated before retry");
    hub.shutdown_all().await;
}

#[tokio::test]
async fn automatic_restart_retry_does_not_wait_for_opportunistic_stale_work() {
    let (hub, session) = live_retry_chat().await;
    let old = session.child.lock().await.clone().expect("live fake child");
    // A stale binary/profile refresh is safe to defer: a transport continuation can still use
    // the current child, while the quiet reaper preserves the eventual replacement.
    hub.respawn_when_quiet(&session);
    session.meta.lock().unwrap().last_turn = Some(
        json!({
            "turnId": "retry-turn", "promptId": "retry-root", "status": "failed",
            "errorText": "HTTP 503",
        })
        .into(),
    );
    *session.work_below_since.lock().unwrap() = 1;
    let generation = session.auto_resume.next_generation();
    session.auto_resume.lock().replace(Mark::Firing("retry-turn".into(), generation));
    assert!(hub.prepare_retry_handoff(&session, "retry-turn", false, generation).await);
    assert!(Arc::ptr_eq(&old, session.child.lock().await.as_ref().unwrap()));
    hub.shutdown_all().await;
}

#[tokio::test]
async fn automatic_restart_retry_stop_retains_the_old_child() {
    for stop_before_wait in [true, false] {
        let (hub, session) = live_retry_chat().await;
        let old = session.child.lock().await.clone().unwrap();
        hub.respawn_when_quiet_required(&session);
        session.meta.lock().unwrap().last_turn = Some(
            json!({
                "turnId":"retry-turn", "promptId":"retry-root", "status":"failed",
                "errorText":"HTTP 503"
            })
            .into(),
        );
        *session.work_below_since.lock().unwrap() = 1;
        let generation = session.auto_resume.next_generation();
        session.auto_resume.lock().replace(Mark::Firing("retry-turn".into(), generation));
        if stop_before_wait {
            hub.stop_auto_resume(&session);
        }
        let waiting_hub = hub.clone();
        let waiting_session = session.clone();
        let waiting = tokio::spawn(async move {
            waiting_hub
                .prepare_retry_handoff(&waiting_session, "retry-turn", false, generation)
                .await
        });
        if !stop_before_wait {
            tokio::time::sleep(Duration::from_millis(150)).await;
            hub.stop_auto_resume(&session);
        }
        // timeout: a test's hang bound; it fails the case instead of hanging the suite.
        assert!(!tokio::time::timeout(Duration::from_secs(2), waiting).await.unwrap().unwrap());
        *session.work_below_since.lock().unwrap() = 0;
        assert!(
            !hub.end_marked_restart_before_retry(&session, generation).await,
            "a cancelled generation must not tear down even after work finishes"
        );
        assert!(Arc::ptr_eq(&old, session.child.lock().await.as_ref().unwrap()));
        hub.shutdown_all().await;
    }
}

#[tokio::test]
async fn automatic_restart_retry_shutdown_preserves_the_durable_schedule() {
    let (hub, session) = live_retry_chat().await;
    let old = session.child.lock().await.clone().unwrap();
    hub.respawn_when_quiet_required(&session);
    session.meta.lock().unwrap().last_turn = Some(
        json!({
            "turnId":"retry-turn", "promptId":"retry-root", "status":"failed",
            "errorText":"HTTP 503"
        })
        .into(),
    );
    *session.work_below_since.lock().unwrap() = 1;
    session.auto_resume.lock().replace(Mark::Waiting {
        turn: "retry-turn".into(),
        retry: Some(retry("retry-turn")),
        _wake: Wake(Arc::new(Notify::new())),
    });
    hub.append(
        &session,
        "mux",
        "auto_resume_scheduled",
        json!({
            "turnId":"retry-turn", "promptId":"retry-root", "attempt":1,
            "at":crate::store::now_ms(), "reason":"transport"
        }),
    );
    let waiting_hub = hub.clone();
    let waiting_session = session.clone();
    let waiting = tokio::spawn(async move {
        waiting_hub
            .auto_resume(
                &waiting_session,
                CutTurn {
                    from: None,
                    prompt_id: "retry-root",
                    turn_id: "retry-turn",
                    control: Control::Local,
                    device: None,
                    trust_gate: false,
                    error: "HTTP 503",
                    not_before: None,
                    slash: None,
                },
                1,
                None,
            )
            .await;
    });
    // timeout: a test's hang bound; it fails the case instead of hanging the suite.
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if matches!(session.auto_resume.lock().as_ref(), Some(Mark::Firing(..))) {
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    hub.restart_requested.store(true, std::sync::atomic::Ordering::SeqCst);
    hub.begin_shutdown();
    // timeout: a test's hang bound; it fails the case instead of hanging the suite.
    tokio::time::timeout(Duration::from_secs(6), waiting).await.unwrap().unwrap();
    assert!(Arc::ptr_eq(&old, session.child.lock().await.as_ref().unwrap()));
    assert!(matches!(session.auto_resume.lock().as_ref(), Some(Mark::Firing(..))));
    let events = hub.events(&session.id, 0, 1000).unwrap();
    assert!(events.iter().any(|event| event.kind == "auto_resume_scheduled"));
    assert!(
        !events.iter().any(|event| event.kind == "auto_resume_skipped"),
        "shutdown replaced the durable retry with a terminal skip"
    );
    hub.shutdown_all().await;
}

#[tokio::test]
async fn exact_prompt_stop_fences_waiting_and_late_retry_without_touching_person() {
    let (hub, session) = retry_chat();
    hub.append(&session,"mux","turn_result",json!({"promptId":"workflow","turnId":"workflow-turn","status":"failed","errorText":"HTTP 503"}));
    for mark in [
        Mark::Ending("workflow-turn".into()),
        Mark::Waiting {
            turn: "workflow-turn".into(),
            retry: Some(retry("workflow-turn")),
            _wake: Wake(Arc::new(Notify::new())),
        },
    ] {
        session.auto_resume.lock().replace(mark);
        assert_eq!(hub.stop_prompt_retry(&session, "workflow").unwrap(), None);
        assert!(hub.stopped_for_test(&session, "workflow-turn"));
        assert!(hub.fire_pending(&session, "workflow-turn").is_err());
        hub.schedule_auto_resume(
            &session,
            "workflow-turn",
            Some(CutTurn {
                from: None,
                prompt_id: "workflow",
                turn_id: "workflow-turn",
                control: Control::Local,
                device: None,
                trust_gate: false,
                error: "HTTP 503",
                not_before: None,
                slash: None,
            }),
        );
        assert!(
            session.auto_resume.lock().is_none(),
            "late terminal scheduling must not re-arm retry"
        );
    }
    let person =
        TurnInfo::prompted("person", "next", "person-turn", "person-prompt", Control::Local);
    *session.turn.lock().unwrap() = Some(person);
    session.auto_resume.lock().replace(Mark::Ending("person-turn".into()));
    hub.cancel_prompt(&session, "workflow").await.unwrap();
    assert_eq!(session.turn().unwrap().prompt_id, "person-prompt");
    assert!(
        matches!(session.auto_resume.lock().as_ref(),Some(Mark::Ending(turn)) if turn=="person-turn")
    );
}

#[tokio::test]
async fn exact_prompt_stop_returns_only_its_running_retry_descendant() {
    let (hub, session) = retry_chat();
    let running = TurnInfo::prompted(
        "auto_resume",
        "continue",
        "retry-turn",
        "workflow~resume-2",
        Control::Local,
    );
    *session.turn.lock().unwrap() = Some(running);
    assert_eq!(
        hub.stop_prompt_retry(&session, "workflow").unwrap().as_deref(),
        Some("workflow~resume-2")
    );
    assert!(hub.stopped_for_test(&session, "retry-turn"));
}

fn retry(turn: &str) -> RetrySummary {
    RetrySummary {
        attempt: 1,
        of: 4,
        reason: RetryReason::Capacity,
        next_at: 9,
        prompt_id: "p".into(),
        turn_id: turn.into(),
    }
}

/// Stop settles a turn whose retry is being decided or waits, with or without its time:
/// with retries off, nothing else records that decision (Codex review, round 3).
#[test]
fn stop_settles_an_ending_or_waiting_turn() {
    let wake = || Wake(Arc::new(Notify::new()));
    let unset = Mark::Waiting { turn: "t1".into(), retry: None, _wake: wake() };
    assert_eq!(settled_by_stop(Some(&unset)).as_deref(), Some("t1"));
    let set = Mark::Waiting { turn: "t1".into(), retry: Some(retry("t1")), _wake: wake() };
    assert_eq!(settled_by_stop(Some(&set)).as_deref(), Some("t1"));
    assert_eq!(settled_by_stop(Some(&Mark::Ending("t1".into()))).as_deref(), Some("t1"));
    for mark in
        [Mark::Firing("t1".into(), 1), Mark::Stopped("t1".into()), Mark::stopping("t1".into(), 1)]
    {
        assert_eq!(settled_by_stop(Some(&mark)), None);
    }
    assert_eq!(settled_by_stop(None), None);
}

/// A row reads its chat's mark again when the retry it read is gone by the time it checks
/// it (the retry fired and its turn started meanwhile), so it shows that retry's decision,
/// never neither (Codex review, round 2).
#[test]
fn a_row_reads_the_mark_again_when_its_retry_moved_on() {
    let mut reads = vec![(None, true), (Some(("t1".to_owned(), retry("t1"))), false)];
    let row = settled_retry_row(|| reads.pop().unwrap(), |_| false);
    assert_eq!(row, (None, true), "the retry started: it is being decided");
    let row = settled_retry_row(|| (Some(("t1".to_owned(), retry("t1"))), false), |t| t == "t1");
    assert_eq!(row, (Some(retry("t1")), false));
    // Superseded every time (a person's prompt took the chat): no retry, nothing deciding.
    let mut count = 0;
    let row = settled_retry_row(
        || {
            count += 1;
            (Some(("t1".to_owned(), retry("t1"))), false)
        },
        |_| false,
    );
    assert_eq!((row, count), ((None, false), ROW_READS));
    assert_eq!(settled_retry_row(|| (None, true), |_| unreachable!()), (None, true));
}

#[test]
fn the_configured_waits_say_how_many_attempts_run() {
    assert_eq!(configured_attempts(None), DEFAULT_DELAYS_MS.len());
    assert_eq!(configured_attempts(Some(&vec![])), 0);
    assert_eq!(configured_attempts(Some(&vec![1_000])), 1);
    assert_eq!(configured_attempts(Some(&vec![1_000; 9])), 9);
    // The ceiling bounds what a configured loop may set, never the default.
    assert!(DEFAULT_DELAYS_MS.len() <= MAX_CONFIGURED_ATTEMPTS);
    assert_eq!(
        checked_delays(&json!(vec![1000; MAX_CONFIGURED_ATTEMPTS + 1])).unwrap().len(),
        MAX_CONFIGURED_ATTEMPTS
    );
}

#[test]
fn attempts_are_counted_from_the_prompt_id() {
    assert_eq!(split_attempt("p1"), ("p1", 0));
    assert_eq!(split_attempt("p1~resume-1"), ("p1", 1));
    assert_eq!(split_attempt("p1~resume-3"), ("p1", 3));
    assert_eq!(split_attempt("~resume-2"), ("~resume-2", 0));
    assert_eq!(split_attempt("p1~resume-x"), ("p1~resume-x", 0));
}

#[test]
fn configured_waits_are_checked() {
    assert_eq!(checked_delays(&json!([])), Some(vec![]));
    assert_eq!(checked_delays(&json!([5000, 60000])), Some(vec![5000, 60000]));
    assert_eq!(checked_delays(&json!([0, 99_999_999])), Some(vec![1_000, 3_600_000]));
    // A loop longer than the default's four is kept: the key configures the whole loop.
    assert_eq!(checked_delays(&json!(vec![1000; 5])).unwrap().len(), 5);
    assert_eq!(checked_delays(&json!(vec![1000; 12])).unwrap().len(), 12);
    assert_eq!(checked_delays(&json!([1000, -5])), None);
    assert_eq!(checked_delays(&json!([1.5])), None);
    assert_eq!(checked_delays(&json!("10s")), None);
    assert_eq!(staggered(u64::MAX, "s"), u64::MAX);
}

/// Every unread steer of the cut turn is quoted: past the old limit of 64, none is dropped.
#[test]
fn every_unread_steer_is_quoted_past_sixty_four() {
    let (hub, session) = retry_chat();
    hub.append(&session, "mux", "turn_started", json!({"turnId": "cut", "promptId": "p"}));
    for n in 0..100 {
        let steer = json!({"steer": true, "turnId": "cut", "promptId": format!("s-{n}"),
                           "text": format!("steer {n}")});
        hub.append(&session, "mux", "user_message", steer);
    }
    hub.append(&session, "mux", "steer_read", json!({"promptId": "s-0"}));
    let unread = hub.unread_steers(&session, "cut");
    assert_eq!(unread.len(), 99);
    assert_eq!((unread[0].as_str(), unread[98].as_str()), ("steer 1", "steer 99"));
}

/// A capacity outage is waited out with no attempt limit: past the configured waits the last
/// one doubles, at most [`super::CAPACITY_MAX_WAIT_MS`] (Leo, 2026-11-23: "I can't even talk
/// to the GUI chats right now because of alleged overload").
#[test]
fn a_capacity_wait_never_runs_out_and_is_capped() {
    let delays = DEFAULT_DELAYS_MS.to_vec();
    let base = |i| super::capacity_wait(i, &delays, "s");
    assert!(base(0) >= 10_000 && base(0) <= 12_000);
    // The default's 20 min fourth wait is capped at the capacity ceiling.
    for i in 3..200 {
        let w = base(i);
        assert!(w >= super::CAPACITY_MAX_WAIT_MS, "attempt {i}: {w}");
        assert!(
            w <= super::CAPACITY_MAX_WAIT_MS + super::CAPACITY_MAX_WAIT_MS / 5,
            "attempt {i}: {w}"
        );
    }
    let short = vec![200, 400];
    assert!((800..=960).contains(&super::capacity_wait(2, &short, "s")), "800 ms plus jitter");
    assert!((1600..=1920).contains(&super::capacity_wait(3, &short, "s")), "1600 ms plus jitter");
}

/// A capacity outage, an account's rate limit and a refused connection (the gateway down) are
/// waited out (Leo, 2026-11-24: "didn't we build auto retries for this? why do they fail
/// instead of waiting it out?"); any other connection error keeps its configured attempts, and
/// An explicit empty wait list keeps finite retries off while capacity and 429 outages retain
/// their durable built-in backoff.
#[test]
fn capacity_rate_limits_and_refused_connections_are_waited_out() {
    let delays = DEFAULT_DELAYS_MS.to_vec();
    let refused = "API Error: Connection refused (ECONNREFUSED)";
    let dropped = "stream disconnected before completion: error sending request";
    assert!(super::waits_it_out(RetryReason::Capacity, "", &delays));
    assert!(super::waits_it_out(RetryReason::RateLimit, "", &delays));
    assert!(super::waits_it_out(RetryReason::Transport, refused, &delays));
    assert!(super::waits_it_out(
        RetryReason::Transport,
        "connect ECONNREFUSED 127.0.0.1:4016",
        &delays
    ));
    assert!(!super::waits_it_out(RetryReason::Transport, dropped, &delays));
    // A joined machine's route refusing its credential is waited out until it answers
    // (`turn_errors::is_route_refused`, lane VMs 2026-11-29 02:08Z).
    let route = crate::turn_errors::route_refused_text();
    assert!(super::waits_it_out(RetryReason::Transport, &route, &delays));
    // A route whose upstream account needs reauth is waited out the same way, never as capacity
    // (`turn_errors::is_route_account_signed_out`, scw-1 2026-12-01).
    let signed_out = "unexpected status 503 Service Unavailable: refresh selected account: token refresh previously failed (401): refresh_token_expired: reauth required";
    assert!(super::waits_it_out(RetryReason::Transport, signed_out, &delays));
    assert!(!super::waits_it_out(RetryReason::Transport, "API Error: Connection error.", &delays));
    // A gateway's own 5xx is an outage that ends when the gateway answers again: waited out, not
    // used up (2026-12-14: two Codex lanes used up every attempt on this 502 and sat failed).
    for gateway in [
        "unexpected status 502 Bad Gateway: upstream request failed, url: http://gw.invalid/v1/responses",
        "API Error: 500 {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Internal server error\"}}",
        "unexpected status 504 Gateway Timeout",
    ] {
        assert_eq!(
            crate::turn_errors::resume_cause(gateway, gateway).and_then(RetryReason::from_cause),
            Some(RetryReason::Transport),
            "{gateway}"
        );
        assert!(super::waits_it_out(RetryReason::Transport, gateway, &delays), "{gateway}");
        assert!(!super::waits_it_out(RetryReason::Transport, gateway, &[]), "{gateway}");
    }
    assert!(!super::waits_it_out(RetryReason::AgentExited, refused, &delays));
    assert!(super::waits_it_out(RetryReason::RateLimit, "", &[]));
    assert!(!super::waits_it_out(RetryReason::Transport, refused, &[]));
    assert_eq!(
        crate::turn_errors::resume_cause(refused, refused).and_then(RetryReason::from_cause),
        Some(RetryReason::Transport)
    );
    // Both errors on the 18 lanes one machine left failed on 2026-11-23 are one of the two.
    for (error, reason) in [
        (
            "API Error: 503 no non-exhausted claude accounts available; next account frees up in 9m (retry after 540s)",
            RetryReason::Capacity,
        ),
        (
            "API Error: Request rejected (429) · This request would exceed your account's rate limit. Please try again later.",
            RetryReason::RateLimit,
        ),
    ] {
        let cause = crate::turn_errors::resume_cause(error, error);
        assert_eq!(cause.and_then(RetryReason::from_cause), Some(reason), "{error}");
    }
}

/// Repeated provider capacity and Codex 429 failures never reach the exhausted path, even when
/// finite waits are disabled. This is the regression for lanes that died after a capacity pause or
/// after `exceeded retry limit, last status: 429 Too Many Requests`.
#[test]
fn capacity_and_429_storms_stay_parked_with_empty_delays() {
    let cases = [
        ("Selected model is at capacity. Please try a different model.", RetryReason::Capacity),
        ("exceeded retry limit, last status: 429 Too Many Requests", RetryReason::RateLimit),
    ];
    for (error, reason) in cases {
        assert_eq!(
            crate::turn_errors::resume_cause(error, error).and_then(RetryReason::from_cause),
            Some(reason),
            "{error}"
        );
        for attempt in 0..64 {
            assert!(super::waits_it_out(reason, error, &[]), "attempt {attempt}: {error}");
            assert!(super::capacity_wait(attempt, &[], "storm") > 0, "attempt {attempt}: {error}");
        }
    }
}

#[test]
fn a_cut_compact_is_sent_again_as_itself() {
    assert_eq!(super::resent_command("/compact"), Some("/compact"));
    assert_eq!(super::resent_command(" /compact keep the plan "), Some("/compact keep the plan"));
    assert_eq!(super::resent_command("/compaction notes"), None);
    assert_eq!(super::resent_command("build it"), None);
}

/// The SR2 pool's 503 as gcp-agent-lane-11 logged it on 2026-11-24.
const POOL_503: &str = "API Error: 503 no non-exhausted claude accounts available; next account frees up in 4m (retry after 203s). This is a server-side issue, usually temporary \u{2014} try again in a moment. If it persists, check your inference gateway (sr2-gateway.tail137216.ts.net:4016).";

/// The gateway's `retry after Ss` is waited out, never less, and chats told the same deadline
/// spread over up to a fifth more instead of all coming back the moment one account frees
/// (2026-11-24: a continuation scheduled at exactly `delayMs: 203000`).
#[test]
fn a_pool_503_waits_out_its_retry_after_jittered_per_chat() {
    let now = 1_000_000;
    let reset = super::reset_hint::reset_at(POOL_503, None, now);
    assert_eq!(reset, Some(now + 203_000));
    let mut seen = std::collections::HashSet::new();
    for chat in 0..40 {
        let at =
            super::jittered_reset(RetryReason::Capacity, reset, now, &format!("chat-{chat}#1"))
                .unwrap();
        assert!((now + 203_000..=now + 203_000 + 203_000 / 5).contains(&at), "chat {chat}: {at}");
        seen.insert(at);
    }
    assert!(seen.len() > 30, "40 chats spread out: {}", seen.len());
    // Another reason's deadline (a usage limit's reset) is kept as it is.
    assert_eq!(super::jittered_reset(RetryReason::RateLimit, reset, now, "s#1"), reset);
    assert_eq!(super::jittered_reset(RetryReason::Capacity, None, now, "s#1"), None);
}

/// A turn the pool's 503 cut reads `capacity` on the session row while acpmux waits it out or
/// runs its continuation, so NOW's failed-turn census does not count it (Leo, 2026-11-24: "21
/// turns just died on '503 no non-exhausted claude accounts available'"); with no
/// continuation coming, and for any other error, it reads `failed` as before.
#[test]
fn a_pool_503_turn_reads_capacity_while_acpmux_holds_it() {
    let last = json!({"turnId": "t1", "promptId": "p", "status": "failed", "errorText": POOL_503, "endedAt": 5});
    let retry = RetrySummary {
        attempt: 2,
        of: 4,
        reason: RetryReason::Capacity,
        next_at: 250_000,
        prompt_id: "p".into(),
        turn_id: "t1".into(),
    };
    let row = super::row_last_turn(Some(&last), Some(&retry), false).unwrap();
    assert_eq!(row["status"], "capacity");
    assert_eq!(row["heldUntil"], 250_000);
    assert_eq!(row["errorText"], POOL_503);
    // Deciding or running its continuation: still held.
    let row = super::row_last_turn(Some(&last), None, true).unwrap();
    assert_eq!(row["status"], "capacity");
    assert!(row.get("heldUntil").is_none());
    // No continuation (auto-resume off, Stop): failed.
    assert_eq!(super::row_last_turn(Some(&last), None, false).unwrap()["status"], "failed");
    // Another error waits under its own name.
    let transport = json!({"turnId": "t1", "status": "failed", "errorText": "stream disconnected"});
    assert_eq!(super::row_last_turn(Some(&transport), None, true).unwrap()["status"], "failed");
    // The row's lane says acpmux is working on it, not failed.
    let summary = json!({"status": "ready", "turn": null, "turnCount": 3,
        "lastTurn": super::row_last_turn(Some(&last), Some(&retry), false)});
    assert_eq!(crate::hub::views::status_indicator(&summary), Some("working"));
    assert_eq!(crate::hub::views::lane(&summary)["state"], "working");
    assert_eq!(crate::hub::views::lane(&summary)["since"], 5);
    assert!(super::row_last_turn(None, Some(&retry), true).is_none());
    // A rate-limit continuation is a capacity hold too (RFD model-overload-smoothing §3.8).
    let limited = RetrySummary { reason: RetryReason::RateLimit, ..retry };
    let row = super::row_last_turn(Some(&last), Some(&limited), false).unwrap();
    assert_eq!(row["status"], "capacity");
    assert_eq!(row["heldUntil"], 250_000);
}

/// #54378: a continuation fired, Stop overtook it, and its task never returns (it died, or
/// hangs). Before, its Stopping mark held the chat for the daemon's life: every Retry answered
/// `retry.busy`. Now the mark ends at its bound, Retry works, and the old task's turn still
/// never starts, nor does its late cleanup take the new retry's mark.
#[test]
fn a_stopped_continuation_whose_task_never_returns_frees_retry_at_its_bound() {
    let bound = std::time::Duration::from_millis(50);
    STOPPING_BOUND_FOR_TEST.with(|b| b.set(Some(bound)));
    let (hub, session) = retry_chat();
    session.meta.lock().unwrap().last_turn = Some(
        json!({
            "turnId": "cut", "promptId": "p", "status": "failed", "errorText": "HTTP 503"
        })
        .into(),
    );
    hub.set_waiting_for_test(&session, "cut", RetryReason::Transport);
    // The continuation fires; its task now never returns (no `clear_fired`).
    let old = hub.fire_pending(&session, "cut").unwrap();
    hub.stop_auto_resume(&session);
    assert!(matches!(session.auto_resume.lock().as_ref(), Some(Mark::Stopping { .. })));
    let busy = hub.claim_failed_turn(&session, None, true).unwrap_err();
    assert!(busy.message.contains("retry.busy"), "{}", busy.message);
    let started = std::time::Instant::now();
    let claimed = loop {
        match hub.claim_failed_turn(&session, None, true) {
            Ok(claimed) => break claimed,
            Err(e) if e.message.contains("retry.busy") => {
                assert!(
                    started.elapsed() < bound * 20,
                    "Retry still busy after {:?}",
                    started.elapsed()
                );
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            Err(e) => panic!("{}", e.message),
        }
    };
    let freed = started.elapsed();
    assert!(freed + std::time::Duration::from_millis(10) >= bound, "freed early: {freed:?}");
    eprintln!("stopping mark: Retry free after {freed:?} (bound {bound:?})");
    let (cut, _, _, new) = claimed;
    assert_eq!(cut, "cut");
    assert_ne!(new, old);
    // The old task wakes at last: its turn is refused, and its cleanup leaves the new mark.
    let turn = || TurnInfo::prompted("acpmux", "continue", "t2", "p~resume-1", Control::Local);
    let refused = hub.start_turn(&session, Some("cut"), Some(old), false, false, turn());
    assert!(refused.unwrap_err().message.contains("stopped"));
    hub.clear_fired(&session, "cut", old);
    assert!(
        matches!(session.auto_resume.lock().as_ref(), Some(Mark::Firing(t, g)) if t == "cut" && *g == new)
    );
    // The person's Retry starts its turn.
    hub.start_turn(&session, Some("cut"), Some(new), false, false, turn()).unwrap();
    assert!(session.auto_resume.lock().is_none());
    STOPPING_BOUND_FOR_TEST.with(|b| b.set(None));
}

#[test]
fn refused_restart_is_bounded_to_attempt_two_then_every_third() {
    let refused = "API Error: Unable to connect to API (ECONNREFUSED)";
    let due: Vec<usize> = (1..=12)
        .filter(|&a| super::super::stale_host_respawn::refused_restart_due(refused, a))
        .collect();
    assert_eq!(due, vec![2, 5, 8, 11]);
    assert!(!super::super::stale_host_respawn::refused_restart_due("HTTP 503", 2));
}

#[tokio::test]
async fn a_refused_retry_ends_the_agent_before_resending_and_logs_it() {
    let (hub, session) = live_retry_chat().await;
    let refused = "API Error: Unable to connect to API (ECONNREFUSED)";
    session.meta.lock().unwrap().last_turn = Some(
        json!({
            "turnId": "retry-turn", "promptId": "retry-root", "status": "failed",
            "errorText": refused,
        })
        .into(),
    );
    let generation = session.auto_resume.next_generation();
    session.auto_resume.lock().replace(Mark::Firing("retry-turn".into(), generation));
    // Attempt 3 is off the schedule: the live agent stays.
    assert!(!hub.end_refused_before_retry(&session, "retry-turn", refused, 3, generation).await);
    assert!(session.child.lock().await.is_some());
    // Attempt 2: the agent ends, so the retry's prompt starts a fresh one.
    assert!(hub.end_refused_before_retry(&session, "retry-turn", refused, 2, generation).await);
    assert!(session.child.lock().await.is_none(), "refused retry kept the old agent");
    assert!(hub.prepare_retry_handoff(&session, "retry-turn", false, generation).await);
    let logged: Vec<_> = hub
        .events(&session.id, 0, 100_000)
        .unwrap()
        .into_iter()
        .filter(|r| r.kind == "auto_resume_refused_restart")
        .map(|r| r.msg)
        .collect();
    assert_eq!(logged.len(), 1, "{logged:?}");
    assert_eq!(logged[0]["attempt"], 2);
    assert_eq!(logged[0]["ended"], true);
    hub.shutdown_all().await;
}

/// A chat this machine started (no `remote_origin`) on Claude, as a lane VM's chat is.
fn local_claude_chat() -> (Arc<Hub>, Arc<Session>) {
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let meta = serde_json::from_value(json!({"schema":crate::store::META_SCHEMA,"id":"lane-claude",
            "name":"Lane claude","harness":"claude","cwd":"/tmp","status":"closed","createdAt":1,"updatedAt":1})).unwrap();
    store.save(&meta).unwrap();
    let hub = Hub::new(config, store);
    let session = hub.resolve("lane-claude").unwrap();
    (hub, session)
}

async fn dispatch_as(
    hub: &Arc<Hub>,
    session: &Arc<Session>,
    provenance: Option<&Value>,
) -> Result<(), RpcError> {
    hub.check_dispatch(session, Control::Web, false, true, None, "p", "t", "acpmux", provenance)
        .await
}

/// A Web turn the daemon resumes itself (a paired phone's steer raised it, or its record is gone
/// and reads as Web) is not a device prompting a Claude chat of this machine: D13 does not refuse
/// the continuation (one lane VM: 429 `auto resume refused: Only the cmux app on this Mac`,
/// the chats left `stranded: agent exited`). A person's retry and a plain Web prompt still are.
#[tokio::test]
async fn the_daemons_own_resume_of_a_web_turn_is_not_refused_by_d13() {
    let (hub, session) = local_claude_chat();
    let resume = json!({"kind": "auto_resume", "promptId": "p", "attempt": 1, "turnId": "t0"});
    let manual = json!({"kind": "auto_resume", "promptId": "p", "attempt": 1, "turnId": "t0", "manual": true});
    let refused = |e: Result<(), RpcError>| {
        e.err().and_then(|e| e.data).is_some_and(|d| d["reason"] == "remote.local_claude_session")
    };
    assert!(refused(dispatch_as(&hub, &session, None).await), "a Web prompt is still D13's");
    assert!(refused(dispatch_as(&hub, &session, Some(&manual)).await), "a retry is a person's");
    let own = dispatch_as(&hub, &session, Some(&resume)).await;
    assert!(own.is_ok(), "the daemon's own resume is not held to D13: {own:?}");
}

#[tokio::test]
async fn the_persons_retry_of_a_refused_turn_ends_the_agent_every_time() {
    let (hub, session) = live_retry_chat().await;
    let refused = "API Error: Unable to connect to API (ECONNREFUSED)";
    session.meta.lock().unwrap().last_turn = Some(
        json!({
            "turnId": "retry-turn", "promptId": "retry-root", "status": "failed",
            "errorText": refused,
        })
        .into(),
    );
    let generation = session.auto_resume.next_generation();
    session.auto_resume.lock().replace(Mark::Firing("retry-turn".into(), generation));
    // Another error keeps the agent: only a refused connection points at a dead process.
    assert!(
        !hub.end_refused_before_manual_retry(&session, "retry-turn", "HTTP 503", generation).await
    );
    assert!(session.child.lock().await.is_some());
    // A refused one ends it whatever the attempt, so the resend starts a fresh agent.
    assert!(hub.end_refused_before_manual_retry(&session, "retry-turn", refused, generation).await);
    assert!(session.child.lock().await.is_none(), "manual refused retry kept the old agent");
    assert!(hub.prepare_retry_handoff(&session, "retry-turn", false, generation).await);
    let logged: Vec<_> = hub
        .events(&session.id, 0, 100_000)
        .unwrap()
        .into_iter()
        .filter(|r| r.kind == "auto_resume_refused_restart")
        .map(|r| r.msg)
        .collect();
    assert_eq!(logged.len(), 1, "{logged:?}");
    assert_eq!(logged[0]["manual"], true);
    assert_eq!(logged[0]["ended"], true);
    assert!(logged[0].get("attempt").is_none(), "{logged:?}");
    hub.shutdown_all().await;
}

/// Review of #77642 at 1810c8a7, F5: the continuation a compaction sends comes straight here
/// (`compact_first.rs` `compaction_ended`), past the phone check that ran before the compaction.
/// When the Full access of the phone that sent the cut turn ended meanwhile, at the rate limit's
/// reset its words fold into no turn: it is refused, and the hold of the cut turn, past its reset,
/// ends, so what the Mac app queued runs alone.
#[tokio::test]
async fn a_continuation_after_a_compaction_whose_phone_ended_folds_nothing() {
    let (hub, session) = live_retry_chat().await;
    let (phone, _) = hub.pairing.issue_phone("phone").unwrap();
    let limit =
        "API Error: Request rejected (429) · This request would exceed your account's rate limit";
    // The reset came: the continuation decides (`rate_hold_due`); the Mac app's prompt waits.
    hub.hold_for_rate_limit(&session, "cut", crate::store::now_ms(), true);
    // The compaction's turn ended; its continuation answers for it (`compaction_ended`).
    session.meta.lock().unwrap().last_turn = Some(
        json!({
            "turnId": "compacted", "promptId": "p-cut~compact-1", "status": "completed"
        })
        .into(),
    );
    hub.set_waiting_for_test(&session, "compacted", RetryReason::RateLimit);
    let mac = json!({"text": "from-the-mac", "client": "test", "promptId": "q-mac",
        "turnId": "t-mac", "prompt": [{"type": "text", "text": "from-the-mac"}],
        "control": "local", "trustGate": false});
    hub.append(&session, "mux", "queued", mac);
    hub.restore_queue(&session);
    assert_eq!(session.queue().len(), 1, "the Mac app's prompt waits");
    // The phone's Full access ends while the compaction runs.
    drop(hub.pairing.set_full_access(&phone.id, false).unwrap());
    let cut = CutTurn {
        from: None,
        prompt_id: "p-cut",
        turn_id: "compacted",
        control: Control::Local,
        device: Some(phone.id.as_str()),
        trust_gate: false,
        error: limit,
        not_before: None,
        slash: None,
    };
    hub.auto_resume(&session, cut, 1, None).await;
    let log = hub.events(&session.id, 0, 10_000).unwrap();
    let skips = log.iter().filter(|e| e.kind == "auto_resume_skipped");
    let skipped: Vec<Value> = skips.map(|e| e.msg["skipped"].clone()).collect();
    assert_eq!(skipped, [json!("refused")], "its words folded into the Mac app's turn");
    let refused = log.iter().find(|e| e.kind == "prompt_refused").expect("the refusal");
    assert_eq!(refused.msg["data"]["reason"], "remote.full_access_ended", "{}", refused.msg);
    assert!(Hub::take_rate_note(&session).is_none(), "its words wait for the next turn");
    assert!(!Hub::rate_held(&session), "the hold outlived its reset: nothing would lift it");
    let lifted: Vec<&EventRecord> = log.iter().filter(|e| e.kind == "rate_limit_lifted").collect();
    assert_eq!(lifted.len(), 1, "{lifted:?}");
    assert_eq!(lifted[0].msg["why"], "reset", "{lifted:?}");
    hub.shutdown_all().await;
}

#[test]
fn shutdown_does_not_turn_a_settled_yield_into_an_explicit_stop() {
    let (hub, session) = retry_chat();
    session.edit_meta_for_test(|m| m.status = SessionStatus::Idle);
    session.auto_resume.lock().replace(Mark::Stopped("cut".to_owned()));
    hub.stop_retry_at_shutdown(
        &session,
        std::time::Instant::now() + std::time::Duration::from_secs(1),
    );
    let rows = hub.events(&session.id, 0, 100).unwrap();
    assert!(!rows.iter().any(|r| r.kind == "turn_stop_requested"));
    hub.stop_auto_resume(&session);
    assert!(
        hub.events(&session.id, 0, 100).unwrap().iter().any(|r| r.kind == "turn_stop_requested")
    );
}

#[path = "retry_stop_tests.rs"]
mod retry_stop_tests;
