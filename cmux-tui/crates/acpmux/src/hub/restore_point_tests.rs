//! A load that begins at a restore point gives what a load of the whole log gives
//! (`restore_point.rs`).

use super::*;

/// A memory store that keeps restore points (`keeps`), shared by every hub a test starts over
/// it, as a daemon's next start reads the last one's files.
#[derive(Clone)]
struct PointStore {
    inner: Arc<dyn Store>,
    keeps: bool,
    fail_receipts: Arc<std::sync::atomic::AtomicBool>,
    fail_rebuild: Arc<std::sync::atomic::AtomicBool>,
    points: Arc<StdMutex<HashMap<String, Vec<u8>>>>,
    /// The seq each scan began past, so a test sees where a load began.
    from: Arc<StdMutex<Vec<u64>>>,
}

impl PointStore {
    fn new(keeps: bool) -> Self {
        let mut config = Config::default();
        config.store.mode = crate::config::StoreMode::Memory;
        let inner = crate::store::open(&config.store, std::path::Path::new("/unused")).unwrap();
        let meta: SessionMeta = serde_json::from_value(json!({
            "schema": crate::store::META_SCHEMA, "id": ID, "name": "point",
            "harness": "fake", "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1
        }))
        .unwrap();
        inner.save(&meta).unwrap();
        Self {
            inner: Arc::from(inner),
            keeps,
            fail_receipts: Default::default(),
            fail_rebuild: Default::default(),
            points: Default::default(),
            from: Default::default(),
        }
    }

    /// A daemon start over this store: a hub with the chat listed and its log not read yet, as
    /// a start installs a stored chat (`install_stored_session`); the test reads it.
    fn start(&self) -> (Arc<Hub>, Arc<Session>) {
        let hub = Hub::new_loading(Config::default(), Box::new(self.clone()), Mailbox::memory());
        let meta = hub.store.load(ID).unwrap().unwrap();
        hub.install_stored_session(meta, false, false, true);
        let session = hub.sessions.lock().unwrap().get(ID).cloned().unwrap();
        (hub, session)
    }
}

impl crate::store::StoreOps for PointStore {}
impl Store for PointStore {
    fn list(&self) -> anyhow::Result<Vec<SessionMeta>> {
        self.inner.list()
    }
    fn load(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
        self.inner.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> anyhow::Result<()> {
        self.inner.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> anyhow::Result<()> {
        self.inner.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
        self.inner.events(id, after, limit)
    }
    fn scan(
        &self,
        id: &str,
        after: u64,
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> anyhow::Result<()> {
        self.from.lock().unwrap().push(after);
        self.inner.scan(id, after, visit)
    }
    fn scan_kinds_after(
        &self,
        id: &str,
        after: u64,
        kinds: &[&str],
        visit: &mut dyn FnMut(EventRecord) -> bool,
    ) -> anyhow::Result<()> {
        if kinds.contains(&"steer_stop_requested")
            && self.fail_rebuild.swap(false, Ordering::SeqCst)
        {
            anyhow::bail!("injected rebuild read error");
        }
        if kinds.contains(&crate::protocol::SESSION_STEERING)
            && self.fail_receipts.swap(false, Ordering::SeqCst)
        {
            anyhow::bail!("injected receipt read error");
        }
        self.scan(id, after, &mut |e| !kinds.contains(&e.kind.as_str()) || visit(e))
    }
    fn delete(&self, id: &str) -> anyhow::Result<()> {
        self.inner.delete(id)
    }
    fn restore_point(&self, id: &str) -> Option<Vec<u8>> {
        self.points.lock().unwrap().get(id).cloned()
    }
    fn save_restore_point(&self, id: &str, bytes: &[u8]) -> anyhow::Result<()> {
        if self.keeps {
            self.points.lock().unwrap().insert(id.to_owned(), bytes.to_vec());
        }
        Ok(())
    }
}

const ID: &str = "restore-point-chat";

/// A turn that ran: queued, taken, started, ended.
fn turn(hub: &Hub, s: &Arc<Session>, n: usize) {
    let (p, t) = (format!("p{n}"), format!("t{n}"));
    let text = format!("step {n}");
    let prompt = json!([{"type": "text", "text": text}]);
    hub.append(
        s,
        "mux",
        "queued",
        json!({"promptId": p, "turnId": t, "text": text, "prompt": prompt}),
    );
    hub.append(s, "mux", "dequeued", json!({"promptId": p, "turnId": t}));
    hub.append(s, "in", "user_message", json!({"promptId": p, "turnId": t, "text": text}));
    hub.append(s, "mux", "turn_started", json!({"promptId": p, "turnId": t}));
    hub.append(s, "mux", "turn_result", json!({"turnId": t, "status": "completed"}));
}

/// History up to a quiet point: turns, a branch, a move begun and aborted under an epoch, a
/// held prompt that later ran, a reorder, another agent's message to the inbox.
fn history(hub: &Hub, s: &Arc<Session>) {
    for n in 0..40 {
        turn(hub, s, n);
    }
    hub.append(s, "mux", "git", json!({"gitBranch": "feature/one"}));
    hub.append(s, "mux", "transfer_out", json!({"transferId": "x1", "epoch": 3}));
    hub.append(s, "mux", "transfer_aborted", json!({"transferId": "x1", "epoch": 3}));
    hub.append(s, "mux", "queue_paused", json!({"held": ["p40"], "retrying": []}));
    hub.append(s, "mux", "queue_order", json!({"order": ["p41", "p40"]}));
    turn(hub, s, 40);
    turn(hub, s, 41);
    hub.append(s, "mux", "inbox", json!({"promptId": "m1", "threadId": "th", "from": "lane",
        "class": "result", "kind": "result", "client": "acpmux", "text": "done",
        "prompt": [{"type": "text", "text": "done"}], "sender": {"kind": "agent", "label": "lane"}}));
}

/// What follows the quiet point: a held prompt that still waits, two queued in a reorder, a new
/// branch, a higher epoch, and a turn the restart cut.
fn after(hub: &Hub, s: &Arc<Session>) {
    turn(hub, s, 42);
    hub.append(s, "mux", "git", json!({"gitBranch": "feature/two"}));
    hub.append(s, "mux", "transfer_out", json!({"transferId": "x2", "epoch": 5}));
    hub.append(s, "mux", "transfer_aborted", json!({"transferId": "x2", "epoch": 5}));
    for n in [50, 51, 52] {
        let (p, t) = (format!("p{n}"), format!("t{n}"));
        hub.append(
            s,
            "mux",
            "queued",
            json!({"promptId": p, "turnId": t, "text": p,
            "prompt": [{"type": "text", "text": p}]}),
        );
    }
    hub.append(s, "mux", "queue_paused", json!({"held": ["p51"], "retrying": []}));
    hub.append(s, "mux", "queue_order", json!({"order": ["p52", "p50", "p51"]}));
    hub.append(
        s,
        "mux",
        "queued",
        json!({"promptId": "p53", "turnId": "t53", "text": "cut",
        "prompt": [{"type": "text", "text": "cut"}]}),
    );
    hub.append(s, "mux", "dequeued", json!({"promptId": "p53", "turnId": "t53"}));
    hub.append(s, "in", "user_message", json!({"promptId": "p53", "turnId": "t53", "text": "cut"}));
    hub.append(s, "mux", "turn_started", json!({"promptId": "p53", "turnId": "t53"}));
}

/// What a load restored, as a later reader sees it.
fn restored(hub: &Arc<Hub>, s: &Arc<Session>, from: u64) -> Value {
    let queue: Vec<Value> = s
        .queue
        .lock()
        .unwrap()
        .iter()
        .map(|q| json!({"prompt": q.prompt_id, "held": q.held}))
        .collect();
    let branch = hub.git_branch_now(&s.meta());
    let written: Vec<Value> = hub
        .store
        .events(ID, from, usize::MAX)
        .unwrap()
        .into_iter()
        .map(
            |e| json!({"kind": e.kind, "detail": e.msg.get("detail"), "turn": e.msg.get("turnId")}),
        )
        .collect();
    let inbox = s.inbox().items.iter().map(|i| i.prompt_id.clone()).collect::<Vec<_>>();
    json!({"queue": queue, "branch": branch, "epoch": s.ownership_epoch(),
           "blocked": s.transfer_blocked(), "moving": s.moving(), "written": written,
           "inbox": inbox})
}

/// The same chat loaded twice, once from the restore point a quiet load saved and once from the
/// whole log: the same queue, holds, order, branch, epoch, authority, inbox, and the same records
/// written (the cut turn's end and continuation).
#[test]
fn a_load_from_the_restore_point_restores_what_a_whole_log_load_does() {
    let (pointed, whole) = (PointStore::new(true), PointStore::new(false));
    let mut quiet_seq = 0;
    for store in [&pointed, &whole] {
        let (hub, s) = store.start();
        history(&hub, &s);
        hub.save_meta(&s);
        // A quiet start: nothing waits, nothing is written; the first store saves a point.
        let (hub, s) = store.start();
        hub.load_session_log(&s);
        let seq = s.seq.load(Ordering::SeqCst);
        if store.keeps {
            let point = hub.read_restore_point(&s).expect("a quiet load saves a restore point");
            assert_eq!(point.seq, seq, "the point is the seq the load read through");
            assert_eq!(point.ownership_epoch, 3);
            assert_eq!(point.queue.git_branch.as_deref(), Some("feature/one"));
            quiet_seq = seq;
        }
        after(&hub, &s);
        hub.save_meta(&s);
    }
    let (a_hub, a) = pointed.start();
    let (b_hub, b) = whole.start();
    let last = a.seq.load(Ordering::SeqCst);
    assert_eq!(last, b.seq.load(Ordering::SeqCst), "the two logs differ before the loads");

    pointed.from.lock().unwrap().clear();
    whole.from.lock().unwrap().clear();
    a_hub.load_session_log(&a);
    b_hub.load_session_log(&b);

    // Every fold begins at the point. What still reads from the start is outside the folds:
    // the cut turn's settlement (its continuation looks up its prompt, `restart_resume.rs`) and
    // the inbox of a hub outside a runtime, read with its log (`Session::inbox`).
    let began = pointed.from.lock().unwrap().clone();
    let whole_began = whole.from.lock().unwrap().clone();
    let from_start = |b: &[u64]| b.iter().filter(|s| **s == 0).count();
    assert!(
        from_start(&began) < from_start(&whole_began),
        "a load from a restore point read as much from the log's start as a whole load: \
         {began:?} against {whole_began:?}"
    );
    assert!(began.contains(&quiet_seq), "{began:?}");
    let (a, b) = (restored(&a_hub, &a, last), restored(&b_hub, &b, last));
    assert_eq!(a, b, "a load from the restore point differs from a whole-log load");
    assert_eq!(a["epoch"], 5, "{a:#}");
    assert_eq!(a["branch"], "feature/two", "{a:#}");
    assert!(
        a["written"].as_array().unwrap().iter().any(|e| e["detail"] == "outcome_unknown"),
        "{a:#}"
    );
}

/// A load that does not end quiet (a prompt still waits) keeps the point it began from, and a
/// point whose record no longer matches the log is not used.
#[test]
fn a_restore_point_moves_only_at_a_quiet_load_and_matches_its_log() {
    let store = PointStore::new(true);
    let (hub, s) = store.start();
    history(&hub, &s);
    hub.save_meta(&s);
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    let first = hub.read_restore_point(&s).expect("a point").seq;
    hub.append(
        &s,
        "mux",
        "queued",
        json!({"promptId": "w", "turnId": "tw", "text": "w",
        "prompt": [{"type": "text", "text": "w"}]}),
    );
    hub.save_meta(&s);

    let (hub, s) = store.start();
    hub.load_session_log(&s);
    assert_eq!(hub.read_restore_point(&s).map(|p| p.seq), Some(first), "a waiting prompt moved it");
    assert_eq!(s.queue.lock().unwrap().len(), 1);

    // The record at the point's seq is not the one the point names: the log was replaced.
    let mut point = hub.read_restore_point(&s).unwrap();
    point.at += 1;
    hub.store.save_restore_point(ID, &serde_json::to_vec(&point).unwrap()).unwrap();
    assert!(hub.read_restore_point(&s).is_none(), "a point that does not match its log was used");
}

/// A load reads the chat's stop records into the set the first prompt checks (`start_turn`), from
/// the point's carry and the records past it only, and the point it saves carries them: the first
/// prompt after a restart scans no segment for them (goal infinite-chats, restart first send).
#[test]
fn a_load_reads_the_prompt_stops_from_the_point_and_past_it() {
    let store = PointStore::new(true);
    let (hub, s) = store.start();
    history(&hub, &s);
    hub.append(&s, "mux", "prompt_stop_requested", json!({"promptId": "p3"}));
    hub.save_meta(&s);
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    assert_eq!(hub.prompt_stops_carry(&s), Some(vec!["p3".to_owned()]), "the load read no stop");
    let point = hub.read_restore_point(&s).expect("a quiet load saves a point");
    assert_eq!(point.prompt_stops, Some(vec!["p3".to_owned()]), "the point carries no stop");

    // A stop the point alone names is kept (the log before the point is not read again), and
    // one past the point is read.
    let mut point = point;
    point.prompt_stops = Some(vec!["only-in-point".to_owned()]);
    hub.store.save_restore_point(ID, &serde_json::to_vec(&point).unwrap()).unwrap();
    hub.append(&s, "mux", "prompt_stop_requested", json!({"promptId": "p60"}));
    hub.save_meta(&s);
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    assert_eq!(
        hub.prompt_stops_carry(&s),
        Some(vec!["only-in-point".to_owned(), "p60".to_owned()]),
        "the load read the log before its point, or missed the stop past it"
    );

    // A point saved before points carried stops reads the whole log for them.
    let mut old = hub.read_restore_point(&s).expect("a point");
    old.prompt_stops = None;
    hub.store.save_restore_point(ID, &serde_json::to_vec(&old).unwrap()).unwrap();
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    assert_eq!(
        hub.prompt_stops_carry(&s),
        Some(vec!["p3".to_owned(), "p60".to_owned()]),
        "a point with no carry did not read the whole log"
    );
}

/// Marks the stored chat closed, as ending it does.
fn close_stored(store: &PointStore) {
    let mut meta = store.load(ID).unwrap().unwrap();
    meta.status = SessionStatus::Closed;
    store.save(&meta).unwrap();
}

/// An ended chat whose log has no open turn gets a restore point at its first load, so the next
/// start does not fold its log again; one that ended with a turn open does not (it is not
/// settled while closed, and a reopened chat must still see that turn).
#[test]
fn a_closed_chat_gets_a_restore_point_unless_a_turn_is_open() {
    let store = PointStore::new(true);
    let (hub, s) = store.start();
    history(&hub, &s);
    hub.save_meta(&s);
    close_stored(&store);
    let (hub, s) = store.start();
    assert_eq!(s.status(), SessionStatus::Closed);
    hub.load_session_log(&s);
    assert!(hub.read_restore_point(&s).is_some_and(|p| p.seq > 0), "a closed chat got no point");

    let store = PointStore::new(true);
    let (hub, s) = store.start();
    history(&hub, &s);
    hub.append(&s, "mux", "turn_started", json!({"promptId": "pz", "turnId": "tz"}));
    hub.save_meta(&s);
    close_stored(&store);
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    assert!(hub.read_restore_point(&s).is_none(), "a point was saved past an open turn");
}

/// A chat with a message another agent's paused pair still holds for it gets a restore point
/// that carries the hold, and a load from it holds the message as a whole-log load does.
#[test]
fn a_chat_with_a_held_pair_message_gets_a_point_that_carries_it() {
    let store = PointStore::new(true);
    let (hub, s) = store.start();
    history(&hub, &s);
    hub.append(&s, "mux", "agent_pair_paused", json!({"peer": "peer-a", "reason": "cap"}));
    hub.append(
        &s,
        "mux",
        "agent_pair_held",
        json!({"from": "peer-a", "to": ID, "promptId": "held1", "client": "acpmux",
               "prompt": [{"type": "text", "text": "held"}],
               "provenance": {"kind": "subsession_message", "from": "peer-a", "to": ID}}),
    );
    hub.save_meta(&s);
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    let point = hub.read_restore_point(&s).expect("a held pair message blocked the point");
    assert_eq!(point.queue.pairs.len(), 2, "{:?}", point.queue.pairs);
    assert_eq!(hub.pair_holds(), 1);

    // The next start folds nothing before the point and holds the message all the same.
    store.from.lock().unwrap().clear();
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    assert_eq!(hub.pair_holds(), 1, "a load from the point lost the held message");
    assert!(store.from.lock().unwrap().contains(&point.seq), "{:?}", store.from.lock().unwrap());
}

#[test]
fn turn_end_restore_point_advances_so_next_restart_skips_completed_turns() {
    let (pointed, whole) = (PointStore::new(true), PointStore::new(false));
    let mut after_history = 0;
    for store in [&pointed, &whole] {
        let (hub, s) = store.start();
        hub.load_session_log(&s);
        history(&hub, &s);
        hub.save_meta(&s);
        let seq = s.seq.load(Ordering::SeqCst);
        if store.keeps {
            assert!(
                hub.save_restore_point_now(&s),
                "quiet turn-end save should advance restore point without a restart"
            );
            let saved = hub.read_restore_point(&s).expect("restore point saved at turn end");
            assert_eq!(saved.seq, seq);
            assert_eq!(saved.ownership_epoch, 3);
            assert_eq!(saved.queue.git_branch.as_deref(), Some("feature/one"));
            after_history = seq;
        }
        // Appending an open turn and queued prompts simulates restarting mid-turn.
        after(&hub, &s);
        if store.keeps {
            assert!(
                !hub.save_restore_point_now(&s),
                "must not advance restore point past an open turn or queued prompts"
            );
        }
        hub.save_meta(&s);
    }

    let (a_hub, a) = pointed.start();
    let (b_hub, b) = whole.start();
    let last = a.seq.load(Ordering::SeqCst);
    assert_eq!(last, b.seq.load(Ordering::SeqCst));

    pointed.from.lock().unwrap().clear();
    a_hub.load_session_log(&a);
    b_hub.load_session_log(&b);

    assert_eq!(
        restored(&a_hub, &a, last),
        restored(&b_hub, &b, last),
        "turn-end restore point must restore the exact same state as a whole-log fold"
    );
    let starts = pointed.from.lock().unwrap().clone();
    let at_point = starts.iter().filter(|&&seq| seq == after_history).count();
    assert!(
        at_point >= 6,
        "expected startup folds to resume from turn-end restore point {after_history}, got {starts:?}"
    );
}

fn split_steer(store: &PointStore, extension: bool) -> (Arc<Hub>, Arc<Session>) {
    split_steer_at_result(store, extension, true)
}

fn split_steer_at_result(
    store: &PointStore,
    extension: bool,
    result: bool,
) -> (Arc<Hub>, Arc<Session>) {
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    hub.append(
        &s,
        "mux",
        "user_message",
        json!({"turnId":"t1","promptId":"p1","client":"acpmux","text":"old"}),
    );
    hub.append(&s, "mux", "turn_started", json!({"turnId":"t1","promptId":"p1"}));
    hub.append(&s,"mux","user_message",json!({"turnId":"t1","promptId":"correction","steer":true,"client":"acpmux","control":"local","text":"new"}));
    let method = if extension { crate::protocol::SESSION_STEERING } else { "session/prompt" };
    hub.append_logged(
        &s,
        "out",
        method,
        json!({"id":17,"params":{"_meta":{"steer":true,"promptId":"correction"}}}),
        Some(8),
    );
    if !result {
        return (hub, s);
    }
    hub.append(
        &s,
        "mux",
        "turn_result",
        json!({"turnId":"t1","promptId":"p1","stopReason":"end_turn","status":"completed"}),
    );
    (hub, s)
}

fn refuse(hub: &Hub, s: &Arc<Session>, extension: bool) {
    let answer = if extension {
        json!({"id":17,"result":{"outcome":"promptRequired"}})
    } else {
        json!({"id":17,"error":{"message":crate::claude_stdio::STEER_NO_TURN,"code":-32602}})
    };
    hub.append_logged(s, "in", "response", answer, Some(10));
    hub.save_meta(s);
}

fn load_prompts(store: &PointStore) -> Vec<String> {
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    let ids = s.queue.lock().unwrap().iter().map(|q| q.prompt_id.clone()).collect();
    hub.save_meta(&s);
    ids
}

#[test]
fn a_quiet_point_cannot_split_a_refusal_from_its_steer() {
    for extension in [false, true] {
        let store = PointStore::new(true);
        let (hub, s) = split_steer(&store, extension);
        hub.save_restore_point_now(&s);
        refuse(&hub, &s, extension);
        for _ in 0..2 {
            assert_eq!(load_prompts(&store), ["correction"]);
        }
    }
}

#[test]
fn a_late_refusal_after_an_idle_stop_stays_stopped() {
    for extension in [false, true] {
        let store = PointStore::new(false);
        let (hub, s) = split_steer(&store, extension);
        hub.stop_auto_resume(&s);
        refuse(&hub, &s, extension);
        assert!(load_prompts(&store).is_empty());
        let (reopened, chat) = store.start();
        reopened.load_session_log(&chat);
        let result = reopened.logged_prompt(&chat, "p1").unwrap().unwrap();
        assert_eq!(result["stopReason"], "end_turn");
        assert_eq!(result["_meta"]["acpmux"]["status"], "completed");
    }
}

#[test]
fn a_crash_during_direct_fallback_admission_keeps_the_unstarted_correction() {
    for extension in [false, true] {
        let store = PointStore::new(false);
        let (hub, s) = split_steer(&store, extension);
        refuse(&hub, &s, extension);
        hub.append(&s,"mux","user_message",json!({"turnId":"t2","promptId":"correction","client":"acpmux","control":"local","text":"new"}));
        hub.save_meta(&s);
        for _ in 0..2 {
            assert_eq!(load_prompts(&store), ["correction"]);
        }
    }
}

#[tokio::test]
async fn a_host_lost_after_loading_keeps_an_earlier_refusal_before_the_restored_queue() {
    let store = PointStore::new(false);
    let (hub, s) = split_steer(&store, true);
    hub.append(
        &s,
        "mux",
        "queued",
        json!({"turnId":"b","promptId":"later","text":"later","client":"acpmux","control":"local"}),
    );
    refuse(&hub, &s, true);
    let (hub, s) = store.start();
    hub.load_plan.lock().unwrap().hosted.insert(ID.into());
    hub.load_session_log(&s);
    let prompts =
        || s.queue.lock().unwrap().iter().map(|q| q.prompt_id.clone()).collect::<Vec<_>>();
    assert_eq!(prompts(), ["later"]);
    hub.settle_unadopted().await;
    assert_eq!(prompts(), ["correction", "later"]);
    assert_eq!(load_prompts(&store), prompts());
}

#[test]
fn a_failed_parent_and_scheduled_retry_do_not_revive_a_stopped_correction() {
    for scheduled in [false, true] {
        let store = PointStore::new(false);
        let (hub, s) = store.start();
        hub.load_session_log(&s);
        hub.append(&s, "mux", "turn_started", json!({"turnId":"t1","promptId":"p1"}));
        hub.append(&s,"mux","user_message",json!({"turnId":"t1","promptId":"correction","steer":true,"client":"acpmux","control":"local","text":"new"}));
        hub.append_logged(
            &s,
            "out",
            crate::protocol::SESSION_STEERING,
            json!({"id":17,"params":{"_meta":{"steer":true,"promptId":"correction"}}}),
            Some(8),
        );
        hub.append(&s,"mux","turn_result",json!({"turnId":"t1","promptId":"p1","stopReason":"error","status":"failed","errorText":"bad input"}));
        if scheduled {
            hub.append(
                &s,
                "mux",
                "auto_resume_scheduled",
                json!({"turnId":"t1","promptId":"p1","at":123}),
            );
        }
        hub.stop_auto_resume(&s);
        refuse(&hub, &s, true);
        assert!(!load_prompts(&store).iter().any(|p| p == "correction"), "scheduled={scheduled}");
    }
}

#[test]
fn opposite_direction_responses_do_not_clear_outgoing_steer_ids() {
    for extension in [false, true] {
        let store = PointStore::new(false);
        let (hub, s) = split_steer(&store, extension);
        hub.append_logged(&s, "out", "response", json!({"id":17,"result":{}}), Some(9));
        refuse(&hub, &s, extension);
        assert_eq!(load_prompts(&store), ["correction"]);
    }
}

#[test]
fn an_incomplete_receipt_read_does_not_advance_the_checkpoint() {
    let store = PointStore::new(true);
    let (hub, s) = split_steer(&store, true);
    refuse(&hub, &s, true);
    store.fail_receipts.store(true, Ordering::SeqCst);
    assert!(load_prompts(&store).is_empty());
    assert!(!store.fail_receipts.load(Ordering::SeqCst));
    assert_eq!(load_prompts(&store), ["correction"]);
}

#[test]
fn an_incomplete_rebuild_read_keeps_the_refusal_before_the_next_checkpoint() {
    let store = PointStore::new(true);
    let (hub, s) = split_steer(&store, true);
    refuse(&hub, &s, true);
    store.fail_rebuild.store(true, Ordering::SeqCst);
    assert!(load_prompts(&store).is_empty());
    assert!(!store.fail_rebuild.load(Ordering::SeqCst));
    assert_eq!(load_prompts(&store), ["correction"]);
}

#[test]
fn an_incomplete_receipt_must_not_resume_an_open_turn_without_its_refusal() {
    let store = PointStore::new(true);
    let (hub, s) = split_steer_at_result(&store, true, false);
    refuse(&hub, &s, true);
    store.fail_receipts.store(true, Ordering::SeqCst);
    assert!(load_prompts(&store).is_empty());
    assert!(!store.fail_receipts.load(Ordering::SeqCst));
    let prompts = load_prompts(&store);
    assert_eq!(prompts.iter().filter(|p| *p == "correction").count(), 1, "{prompts:?}");
}

#[test]
fn a_superseded_retry_does_not_redirect_stop_from_the_latest_correction() {
    let store = PointStore::new(false);
    let (hub, s) = split_steer(&store, true);
    hub.append(&s, "mux", "auto_resume_skipped", json!({"turnId":"t0","skipped":"superseded"}));
    hub.stop_auto_resume(&s);
    refuse(&hub, &s, true);
    assert!(load_prompts(&store).is_empty());
}

#[test]
fn stopping_while_the_result_is_being_delivered_preserves_completion() {
    let store = PointStore::new(false);
    let (hub, s) = split_steer(&store, true);
    hub.set_ending_for_test(&s, Some("t1"));
    hub.stop_auto_resume(&s);
    refuse(&hub, &s, true);
    assert!(load_prompts(&store).is_empty());
    let (reopened, chat) = store.start();
    reopened.load_session_log(&chat);
    let result = reopened.logged_prompt(&chat, "p1").unwrap().unwrap();
    assert_eq!(result["_meta"]["acpmux"]["status"], "completed", "{result}");
}

#[test]
fn a_confirmed_yield_remains_cancelled_on_resend_after_restart() {
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    for (id, seq, cancelled) in [("t1", Some(9), true), ("t0", Some(9), false), ("t1", None, false)]
    {
        let store = PointStore::new(true);
        let (hub, s) = split_steer_at_result(&store, true, false);
        hub.append_logged(
            &s,
            "out",
            "session/cancel",
            json!({"params":{"_meta":{"acpmux":{"yieldedTurn":id}}}}),
            seq,
        );
        refuse(&hub, &s, true);
        for _ in 0..2 {
            let (reopened, chat) = store.start();
            reopened.load_session_log(&chat);
            let first = reopened.logged_prompt(&chat, "p1").unwrap().unwrap();
            let outcome = runtime.block_on(async {
                tokio::time::timeout(
                    std::time::Duration::from_secs(5),
                    reopened.prompt_outcome(&chat, "p1"),
                )
                .await
                .unwrap()
            });
            if cancelled {
                assert_eq!(first["stopReason"], "cancelled", "{first}");
                assert_eq!(first["_meta"]["acpmux"]["status"], "cancelled");
                assert_eq!(outcome.unwrap()["stopReason"], "cancelled");
            } else {
                assert_eq!(first["_meta"]["acpmux"]["status"], "failed", "{first}");
                assert!(outcome.is_err(), "an unrelated or unsent cancel is not proof");
            }
            reopened.save_meta(&chat);
        }
    }
}

#[test]
fn a_refused_private_steer_does_not_strand_next_input_or_the_yielded_parent() {
    let store = mixed_refusals(true);
    for _ in 0..2 {
        let (reopened, chat) = store.start();
        reopened.load_session_log(&chat);
        let ids: Vec<_> = chat.queue.lock().unwrap().iter().map(|q| q.prompt_id.clone()).collect();
        assert_eq!(ids, ["public"]);
        assert_eq!(
            reopened.logged_prompt(&chat, "p1").unwrap().unwrap()["stopReason"],
            "cancelled"
        );
        assert!(reopened.logged_prompt(&chat, "private").is_none());
        reopened.save_restore_point_now(&chat);
        reopened.save_meta(&chat);
    }
    let (again, chat) = store.start();
    again.load_session_log(&chat);
    assert!(!again.knows_prompt(&chat, "private", true));
    again.append(
        &chat,
        "mux",
        "user_message",
        json!({"turnId":"t2","promptId":"private","client":"acpmux","text":"resubmitted"}),
    );
    again.append(&chat, "mux", "turn_started", json!({"turnId":"t2","promptId":"private"}));
    again.append(
        &chat,
        "mux",
        "turn_result",
        json!({"turnId":"t2","promptId":"private","stopReason":"end_turn","status":"completed"}),
    );
    let result = again.logged_prompt(&chat, "private").unwrap().unwrap();
    assert_eq!(result["stopReason"], "end_turn", "{result}");
    assert_eq!(result["_meta"]["acpmux"]["turnId"], "t2");
}

fn mixed_refusals(yielded: bool) -> PointStore {
    let store = PointStore::new(true);
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    hub.append(
        &s,
        "mux",
        "user_message",
        json!({"turnId":"t1","promptId":"p1","client":"acpmux","text":"old"}),
    );
    hub.append(&s, "mux", "turn_started", json!({"turnId":"t1","promptId":"p1"}));
    for (request, prompt) in [(17, "private"), (18, "public")] {
        let mut msg = json!({"turnId":"t1","promptId":prompt,"steer":true,"client":"acpmux","control":"local","text":prompt});
        if request == 17 {
            msg["hiddenContext"] = json!(true);
        }
        hub.append(&s, "mux", "user_message", msg);
        hub.append_logged(
            &s,
            "out",
            crate::protocol::SESSION_STEERING,
            json!({"id":request,"params":{"_meta":{"steer":true,"promptId":prompt}}}),
            Some(request),
        );
    }
    if yielded {
        hub.append_logged(
            &s,
            "out",
            "session/cancel",
            json!({"params":{"_meta":{"acpmux":{"yieldedTurn":"t1"}}}}),
            Some(19),
        );
    }
    for request in [17, 18] {
        hub.append_logged(
            &s,
            "in",
            "response",
            json!({"id":request,"result":{"outcome":"promptRequired"}}),
            Some(request + 3),
        );
    }
    hub.save_meta(&s);
    store
}

#[test]
fn a_refused_private_steer_is_absent_from_a_restart_continuation() {
    continued_after_refusal(false);
}

#[test]
fn a_refused_private_steer_cannot_authorize_rerunning_a_restored_parent() {
    continued_after_refusal(true);
}

fn continued_after_refusal(restored: bool) {
    let store = mixed_refusals(false);
    let (hub, chat) = store.start();
    if restored {
        chat.recovery_pending.store(true, Ordering::SeqCst);
        assert!(hub.recover_pending(&chat, Some(&Default::default())));
    } else {
        hub.load_session_log(&chat);
    }
    let mut queued = Vec::new();
    store
        .inner
        .scan_kinds_after(&chat.id, 0, &["queued"], &mut |e| {
            queued.push(e.msg);
            true
        })
        .unwrap();
    assert_eq!(queued.len(), 2, "{queued:?}");
    let direct = queued.iter().filter(|q| q["promptId"] == "public").count();
    assert_eq!(direct, 1, "{queued:?}");
    let continuation = queued.iter().find(|q| q["promptId"] != "public").unwrap();
    let text = continuation["text"].as_str().unwrap();
    assert!(text.contains("old"), "{text}");
    assert!(!text.contains("private") && !text.contains("public"), "{text}");
    assert!(hub.logged_prompt(&chat, "private").is_none());
    assert!(hub.logged_prompt(&chat, "p1").is_some());
}

#[test]
fn a_refused_private_steer_stays_out_of_full_and_missed_transcripts() {
    let store = mixed_refusals(false);
    let (hub, chat) = store.start();
    hub.load_session_log(&chat);
    hub.append(
        &chat,
        "mux",
        "user_message",
        json!({"turnId":"new","promptId":"private","text":"replacement","client":"acpmux"}),
    );
    chat.meta.lock().unwrap().agent_behind_seq = Some(1);
    let missed = hub.missed_turns(&chat, 65536).unwrap();
    let full = hub.transcript(&chat, 65536, "next").unwrap();
    for input in [missed["text"].as_str().unwrap(), &full] {
        assert!(input.contains("replacement"), "{input}");
        assert!(input.contains("public"), "{input}");
        assert!(!input.contains("private"), "{input}");
    }
}

#[test]
fn a_hidden_correction_without_a_host_tap_cannot_be_rerun_by_its_sender() {
    check_steer_receipt("no_tap");
}

#[test]
fn a_hidden_correction_without_a_host_answer_cannot_be_rerun_by_its_sender() {
    check_steer_receipt("no_answer");
}

#[test]
fn an_unconfirmed_correction_survives_its_hidden_parents_resend() {
    check_steer_receipt("hidden_parent");
}

#[test]
fn an_unconfirmed_correction_is_not_acknowledged_by_parent_completion() {
    check_steer_receipt("completed");
}

#[test]
fn an_unconfirmed_correction_does_not_treat_an_unknown_extension_reply_as_a_receipt() {
    check_steer_receipt("unexpected");
}

#[test]
fn an_unconfirmed_correction_survives_another_host_starting() {
    check_steer_receipt("new_host");
}

#[test]
fn a_hidden_correction_with_a_late_confirmed_receipt_keeps_it_across_restarts() {
    check_steer_receipt("injected");
    check_steer_receipt("prompt");
}

#[test]
fn a_hidden_correction_injected_into_idle_opencode_is_still_uncertain() {
    check_steer_receipt("opencode_idle");
    check_steer_receipt("opencode_read");
}

fn check_steer_receipt(case: &str) {
    let store = PointStore::new(true);
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    hub.append(
        &s,
        "mux",
        "user_message",
        if case == "hidden_parent" {
            json!({"turnId":"t1","promptId":"p1","client":"acpmux","text":"old","hiddenContext":true})
        } else {
            json!({"turnId":"t1","promptId":"p1","client":"acpmux","text":"old"})
        },
    );
    hub.append(&s, "mux", "turn_started", json!({"turnId":"t1","promptId":"p1"}));
    hub.append(&s, "mux", "user_message", json!({"turnId":"t1","promptId":"partial","client":"acpmux","steer":true,"text":"omitted-files","hiddenContext":true}));
    if case != "no_tap" {
        hub.append_logged(
            &s,
            "out",
            if case == "prompt" {
                crate::rpc::method::SESSION_PROMPT
            } else {
                crate::protocol::SESSION_STEERING
            },
            json!({"id":29,"params":{"_meta":{"steer":true,"promptId":"partial"}}}),
            Some(29),
        );
    }
    if case == "unexpected" {
        hub.append_logged(
            &s,
            "in",
            "response",
            json!({"id":29,"result":{"outcome":"maybe"}}),
            Some(30),
        );
    }
    let opencode = case.starts_with("opencode");
    let confirmed = matches!(case, "injected" | "prompt" | "opencode_read");
    if opencode {
        s.meta.lock().unwrap().agent_info =
            Some(json!({"name":"OpenCode","version":"2.1.0"}).into());
        if case == "opencode_read" {
            hub.append(&s, "mux", "steer_read", json!({"turnId":"t1","promptId":"partial"}));
        }
    }
    if case == "completed" || confirmed || opencode {
        hub.append(
            &s,
            "mux",
            "turn_result",
            json!({"turnId":"t1","promptId":"p1","status":"completed","stopReason":"end_turn"}),
        );
    }
    if confirmed || opencode {
        let result = if case == "injected" || opencode {
            json!({"outcome":"injected"})
        } else {
            json!({"stopReason":"end_turn"})
        };
        hub.append_logged(&s, "in", "response", json!({"id":29,"result":result}), Some(30));
    }
    if case == "new_host" || confirmed {
        hub.append(&s, "mux", "host_started", json!({}));
    }
    hub.save_meta(&s);
    for pass in 0..2 {
        let (again, chat) = store.start();
        if case == "hidden_parent" && pass == 0 {
            chat.recovery_pending.store(true, Ordering::SeqCst);
            assert!(again.recover_pending(&chat, Some(&Default::default())));
        } else {
            again.load_session_log(&chat);
        }
        let input = again.transcript(&chat, 65536, "next").unwrap();
        // Only the visible text of a confirmed steer belongs in
        // transcript replay. Neither case may create a queued retry.
        if confirmed {
            assert_eq!(input.matches("omitted-files").count(), 1, "{case} {input}");
        } else {
            assert!(!input.contains("omitted-files"), "{input}");
        }
        if case != "hidden_parent" {
            assert!(input.contains("old"), "{input}");
        }
        let mut notices = 0;
        store
            .inner
            .scan_kinds_after(&chat.id, 0, &["queued", "prompt_refused"], &mut |e| {
                if e.kind == "prompt_refused" && e.msg["promptId"] == "partial" {
                    assert_ne!(e.msg["rerunOnResend"], true, "{:?}", e.msg);
                    assert_eq!(e.msg["errorCode"], "correction_unconfirmed");
                    notices += 1;
                }
                if e.kind == "queued" {
                    assert!(!e.msg.to_string().contains("omitted-files"));
                }
                true
            })
            .unwrap();
        assert_eq!(notices, usize::from(!confirmed), "{case}");
        assert!(again.knows_prompt(&chat, "partial", true), "{case}");
        if case == "hidden_parent" {
            assert!(!again.knows_prompt(&chat, "p1", true));
        }
        again.save_meta(&chat);
    }
}

#[test]
fn an_unconfirmed_correction_cannot_mask_the_next_admission_of_the_id() {
    check_later_correction(true)
}

#[test]
fn an_unconfirmed_correction_cannot_lose_the_next_unstarted_admission() {
    check_later_correction(false)
}

fn check_later_correction(ran: bool) {
    let store = PointStore::new(false);
    let (hub, s) = store.start();
    hub.load_session_log(&s);
    hub.append(
        &s,
        "mux",
        "user_message",
        json!({"turnId":"t1","promptId":"p1","client":"acpmux","text":"old"}),
    );
    hub.append(&s, "mux", "turn_started", json!({"turnId":"t1","promptId":"p1"}));
    let steer=hub.append(&s,"mux","user_message",json!({"turnId":"t1","promptId":"again","client":"acpmux","steer":true,"text":"partial","hiddenContext":true}));
    hub.append(&s,"mux","prompt_refused",json!({"steerTurnId":"t1","promptId":"again","steerSeq":steer.seq,"errorCode":"correction_unconfirmed"}));
    hub.append(
        &s,
        "mux",
        "turn_result",
        json!({"turnId":"t1","promptId":"p1","status":"completed","stopReason":"end_turn"}),
    );
    let old = hub.logged_prompt(&s, "again").unwrap().unwrap();
    assert_eq!(old["_meta"]["acpmux"]["status"], "failed", "{old}");
    let body = json!({"turnId":"t2","promptId":"again","client":"acpmux","control":"local","text":"whole"});
    if ran {
        hub.append(&s, "mux", "queued", body);
        hub.append(&s, "mux", "turn_started", json!({"turnId":"t2","promptId":"again"}));
        hub.append(
            &s,
            "mux",
            "turn_result",
            json!({"turnId":"t2","promptId":"again","status":"completed","stopReason":"end_turn"}),
        );
        let result = hub.logged_prompt(&s, "again").unwrap().unwrap();
        assert_eq!(result["_meta"]["acpmux"]["turnId"], "t2", "{result}");
        assert_eq!(result["_meta"]["acpmux"]["status"], "completed", "{result}");
    } else {
        hub.append(&s, "mux", "user_message", body);
        hub.save_meta(&s);
        for _ in 0..2 {
            assert_eq!(load_prompts(&store), ["again"]);
        }
    }
}
