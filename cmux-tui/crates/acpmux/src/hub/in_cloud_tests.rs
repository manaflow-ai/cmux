//! A chat in Cloud answers nothing here, by any path, until it is brought back (`in_cloud.rs`).

use super::*;
use crate::config::{Config, StoreMode};
use std::time::Duration;

fn hub() -> Arc<Hub> {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    Hub::new(cfg, store)
}

async fn chat() -> (Arc<Hub>, Arc<Session>) {
    let hub = hub();
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

fn there() -> InCloud {
    InCloud { chat_id: Some("mv_1".into()), thread_id: Some("th_1".into()), ..InCloud::default() }
}

/// A move under way: by this test's own process, or by one that is gone.
fn moving(list: &Path, alive: bool) -> InCloud {
    let pid = std::process::id();
    let started = crate::daemon::owner_exit::process_start(pid).unwrap() - u64::from(!alive);
    let mover = Mover { pid, started, list: list.to_owned(), move_id: None };
    InCloud { mover: Some(mover), ..InCloud::default() }
}

/// The same, of a mover that names its move `id`.
fn named(list: &Path, id: &str) -> InCloud {
    let mut mark = moving(list, true);
    mark.mover.as_mut().unwrap().move_id = Some(id.into());
    mark
}

/// A memory store whose chats' records are not saved while `full`.
struct FullDisk {
    inner: Box<dyn Store>,
    full: Arc<AtomicBool>,
}

impl Store for FullDisk {
    fn list(&self) -> anyhow::Result<Vec<SessionMeta>> {
        self.inner.list()
    }
    fn load(&self, id: &str) -> anyhow::Result<Option<SessionMeta>> {
        self.inner.load(id)
    }
    fn save(&self, meta: &SessionMeta) -> anyhow::Result<()> {
        anyhow::ensure!(!self.full.load(Ordering::SeqCst), "No space left on device");
        self.inner.save(meta)
    }
    fn append(&self, id: &str, record: &EventRecord) -> anyhow::Result<()> {
        self.inner.append(id, record)
    }
    fn events(&self, id: &str, after: u64, limit: usize) -> anyhow::Result<Vec<EventRecord>> {
        self.inner.events(id, after, limit)
    }
    fn delete(&self, id: &str) -> anyhow::Result<()> {
        self.inner.delete(id)
    }
}

/// A chat that ran a turn here and then went to Cloud.
async fn chat_in_cloud() -> (Arc<Hub>, Arc<Session>) {
    let (hub, s) = chat().await;
    hub.prompt(&s, text("hello"), "test", false).await.unwrap();
    let paused = hub.pause_for_cloud(&s, Some(there())).await.unwrap();
    assert_eq!(paused["inCloud"]["threadId"], "th_1", "{paused}");
    (hub, s)
}

fn text(t: &str) -> Vec<Value> {
    vec![json!({"type": "text", "text": t})]
}

fn turns(hub: &Hub, s: &Session) -> usize {
    let events = hub.events(&s.id, 0, 1_000_000).unwrap();
    events.iter().filter(|e| e.kind == "turn_started").count()
}

/// The refusal names the thread and the way back, and nothing ran or started here.
async fn refused<T: std::fmt::Debug>(hub: &Hub, s: &Session, answer: Result<T, RpcError>) {
    let e = answer.expect_err("a chat in Cloud ran here");
    let data = e.data.clone().unwrap_or_default();
    assert_eq!(data["reason"], "chat.in_cloud", "{e:?}");
    assert_eq!(data["threadId"], "th_1", "{e:?}");
    assert!(e.message.contains("th_1"), "{e:?}");
    assert!(e.message.contains(&format!("cmux chat move {} --on local", s.id)), "{e:?}");
    still_away(hub, s).await;
}

async fn still_away(hub: &Hub, s: &Session) {
    assert_eq!(turns(hub, s), 1, "a turn ran here");
    assert!(s.child.lock().await.is_none(), "an agent started here");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_prompt_is_refused() {
    let (hub, s) = chat_in_cloud().await;
    let answer = hub.prompt(&s, text("go on"), "test", false).await;
    refused(&hub, &s, answer).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_steer_is_refused() {
    let (hub, s) = chat_in_cloud().await;
    let answer = hub.prompt(&s, text("not that"), "test", true).await;
    refused(&hub, &s, answer).await;
}

/// An automation, another agent and a notice prompt as acpmux does.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_automation_an_agent_and_a_notice_are_refused() {
    let (hub, s) = chat_in_cloud().await;
    let notice = json!({"sender": "watcher", "severity": "warn", "title": "a merge"});
    for opts in [
        PromptOptions { prompt_id: Some("automation".into()), ..PromptOptions::default() },
        PromptOptions { agent: Some("lane".into()), ..PromptOptions::default() },
        PromptOptions {
            provenance: Some(crate::prompt_provenance::notice(&notice, "chat")),
            ..PromptOptions::default()
        },
    ] {
        let answer = hub.prompt_with(&s, text("do it"), "acpmux", false, opts).await;
        refused(&hub, &s, answer).await;
    }
}

/// An answer in the agent's place (a mode, a model, a permission) needs its agent.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_agent_start_is_refused() {
    let (hub, s) = chat_in_cloud().await;
    refused(&hub, &s, hub.child_for(&s).await.map(|_| ())).await;
    refused(&hub, &s, hub.wake(&s).await).await;
    refused(&hub, &s, hub.reopen_to_start(&s, 0)).await;
    hub.warm_sessions(std::slice::from_ref(&s.id), 1, false, true).await;
    still_away(&hub, &s).await;
}

/// A chat with an open question does not leave, and once it left, that answer from another device
/// comes too late: it finds no question and wakes nothing.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_answer_wakes_nothing() {
    let (hub, s) = chat().await;
    let (h, c) = (hub.clone(), s.clone());
    let turn = tokio::spawn(async move { h.prompt(&c, text("ask: go"), "test", false).await });
    let asked = async {
        loop {
            let open = s.permissions.lock().unwrap().pending.iter().next().map(|(id, asked)| {
                let options = asked.request["options"].as_array().unwrap();
                let allow = options.iter().find(|o| o["kind"] == "allow_once").unwrap();
                (id.clone(), allow["optionId"].as_str().unwrap().to_owned())
            });
            match open {
                Some(open) => break open,
                None => tokio::time::sleep(Duration::from_millis(5)).await,
            }
        }
    };
    let (id, allow) =
        tokio::time::timeout(Duration::from_secs(20), asked).await.expect("no question came");
    hub.pause_for_cloud(&s, Some(there())).await.expect_err("a chat left with a question open");
    assert!(s.in_cloud().is_none());
    let answer = || {
        let person = super::person::Answerer { person: true, ..Default::default() };
        hub.respond_permission(&s, &id, Some(allow.clone()), None, None, person, Control::Local)
    };
    answer().await.unwrap();
    turn.await.unwrap().unwrap();
    hub.pause_for_cloud(&s, Some(there())).await.unwrap();
    assert!(s.in_cloud().is_some());
    answer().await.expect_err("an answer found a question in a chat that left");
    still_away(&hub, &s).await;
}

/// What a daemon update or a crash leaves: the mark comes back from the saved chat, past the
/// queue's restore, and the daemon neither starts the agent nor counts a move under way.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_daemon_restart_keeps_it_away() {
    let (hub, s) = chat_in_cloud().await;
    let cfg = hub.config.read().await.clone();
    let store = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    store.save(&s.meta()).unwrap();
    for record in hub.events(&s.id, 0, 1000).unwrap() {
        store.append(&s.id, &record).unwrap();
    }
    let next = Hub::new(cfg, store);
    next.begin_startup(false);
    let s = next.resolve(&s.id).unwrap();
    next.session_log(&s).await;
    assert_eq!(s.moving().as_deref(), Some(IN_CLOUD));
    let answer = next.prompt(&s, text("go on"), "test", false).await;
    refused(&next, &s, answer).await;
    assert!(!s.move_under_way());
}

/// A prompt let in just before the pause waits for its turn, and is refused when it comes.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_prompt_already_waiting_is_refused() {
    let (hub, s) = chat().await;
    hub.prompt(&s, text("hello"), "test", false).await.unwrap();
    let turn = s.turn_lock.lock().await;
    let (h, c) = (hub.clone(), s.clone());
    let waiting = tokio::spawn(async move { h.prompt(&c, text("go on"), "test", false).await });
    while s.queued() == 0 {
        tokio::task::yield_now().await;
    }
    hub.mark_in_cloud(&s, Some(there())).unwrap();
    drop(turn);
    let answer = waiting.await.unwrap();
    let e = answer.expect_err("a waiting prompt ran in a chat that left");
    assert_eq!(e.data.unwrap_or_default()["reason"], "chat.in_cloud");
    assert_eq!(turns(&hub, &s), 1);
}

/// The chat stays open and keeps its draft, unlike one that moved to another daemon.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_chat_stays_open_with_its_draft() {
    let (hub, s) = chat().await;
    s.meta.lock().unwrap().composer_draft = Some("half a thought".into());
    hub.pause_for_cloud(&s, Some(there())).await.unwrap();
    assert_ne!(s.status(), SessionStatus::Closed);
    assert_eq!(s.meta().composer_draft.as_deref(), Some("half a thought"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn brought_back_it_runs_here() {
    let (hub, s) = chat_in_cloud().await;
    hub.back_from_cloud(&s, SocketPeer::Unknown, false).unwrap();
    hub.wake(&s).await.unwrap();
    hub.prompt(&s, text("go on"), "test", false).await.unwrap();
    assert_eq!(turns(&hub, &s), 2);
    assert_eq!((s.in_cloud(), s.moving()), (None, None));
}

/// While its mover lives the chat waits, and only that process or a forced call ends the move.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_move_under_way_is_its_movers() {
    let dir = tempfile::tempdir().unwrap();
    let (hub, s) = chat().await;
    let mark = moving(&dir.path().join("moves.json"), true);
    let answer = hub.pause_for_cloud(&s, Some(mark)).await.unwrap();
    assert_eq!(answer["inCloud"], json!({}), "the answer names the mover: {answer}");
    assert!(s.move_under_way());
    let e = hub.prompt(&s, text("go on"), "test", false).await.unwrap_err();
    let data = e.data.unwrap_or_default();
    assert_eq!(
        (&data["reason"], &data["retryable"]),
        (&json!("chat.moving_to_cloud"), &json!(true))
    );
    assert!(hub.back_from_cloud(&s, SocketPeer::Unknown, false).is_err());
    hub.back_from_cloud(&s, SocketPeer::Pid(std::process::id()), false).unwrap();
    hub.prompt(&s, text("go on"), "test", false).await.unwrap();
}

/// A move whose mark could not be saved never began, though its mover lives on: the chat runs here
/// at once. One that was told its thread is there, saved or not.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_move_that_could_not_be_saved_leaves_the_chat_here() {
    let dir = tempfile::tempdir().unwrap();
    let list = dir.path().join("moves.json");
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let mut cfg: Config = serde_json::from_value(json!({
        "harnesses": {"fake": {"argv": ["python3", fake]}},
        "defaultHarness": "fake",
    }))
    .unwrap();
    cfg.store.mode = StoreMode::Memory;
    let inner = crate::store::open(&cfg.store, Path::new("/nonexistent")).unwrap();
    let full = Arc::new(AtomicBool::new(false));
    let hub = Hub::new(cfg, Box::new(FullDisk { inner, full: full.clone() }));
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let s = hub.new_session(req).await.unwrap();
    hub.prompt(&s, text("hello"), "test", false).await.unwrap();

    full.store(true, Ordering::SeqCst);
    let e = hub.pause_for_cloud(&s, Some(named(&list, "m1"))).await.unwrap_err();
    assert_eq!(e.data.unwrap_or_default()["reason"], "store.save_failed");
    assert_eq!((s.in_cloud(), s.moving()), (None, None), "the chat stayed on its way");
    full.store(false, Ordering::SeqCst);
    hub.prompt(&s, text("go on"), "test", false).await.unwrap();
    assert_eq!(turns(&hub, &s), 2);

    // The same move again; then it has its thread, and that is so on a full disk too.
    hub.pause_for_cloud(&s, Some(named(&list, "m1"))).await.unwrap();
    full.store(true, Ordering::SeqCst);
    hub.pause_for_cloud(&s, Some(there())).await.unwrap_err();
    assert_eq!(s.in_cloud(), Some(there()));
    let e = hub.prompt(&s, text("go on"), "test", false).await.unwrap_err();
    assert_eq!(e.data.unwrap_or_default()["reason"], "chat.in_cloud");
    assert_eq!(turns(&hub, &s), 2);
}

/// Its mover never heard the answer of the pause and gives the move up: that frees the chat of this
/// move, before or after the mark is set, and of nothing else.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_move_given_up_frees_the_chat_of_that_move_only() {
    let dir = tempfile::tempdir().unwrap();
    let list = dir.path().join("moves.json");
    let me = SocketPeer::Pid(std::process::id());
    let give_up = |id: &str| json!({"fromCloud": {"move": id}});
    let (hub, s) = chat().await;
    hub.prompt(&s, text("hello"), "test", false).await.unwrap();

    hub.pause_for_cloud(&s, Some(named(&list, "m1"))).await.unwrap();
    // Another move's, another process's, and one with no name are not its to end.
    hub.asked_from_cloud(&s, &give_up("m0"), me).unwrap();
    hub.asked_from_cloud(&s, &give_up("m1"), SocketPeer::Pid(1)).unwrap();
    hub.asked_from_cloud(&s, &json!({"fromCloud": {}}), me).unwrap();
    assert_eq!(s.in_cloud(), Some(named(&list, "m1")));
    hub.asked_from_cloud(&s, &give_up("m1"), me).unwrap();
    assert_eq!((s.in_cloud(), s.moving()), (None, None));
    hub.prompt(&s, text("go on"), "test", false).await.unwrap();

    // The pause itself was still on its way.
    hub.asked_from_cloud(&s, &give_up("m2"), me).unwrap();
    hub.pause_for_cloud(&s, Some(named(&list, "m2"))).await.unwrap_err();
    assert_eq!((s.in_cloud(), s.moving()), (None, None));
    hub.prompt(&s, text("go on"), "test", false).await.unwrap();

    // The next move of the same process is another one.
    hub.pause_for_cloud(&s, Some(named(&list, "m3"))).await.unwrap();
    assert!(s.move_under_way());
    // A chat that has its thread is there, whatever becomes of the move that took it.
    hub.pause_for_cloud(&s, Some(there())).await.unwrap();
    hub.asked_from_cloud(&s, &give_up("m3"), me).unwrap();
    assert_eq!(s.in_cloud(), Some(there()));
}

/// A second move would lose the thread it is in, or run beside the first.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn it_moves_once_at_a_time() {
    let dir = tempfile::tempdir().unwrap();
    let list = dir.path().join("moves.json");
    let (hub, s) = chat_in_cloud().await;
    refused(&hub, &s, hub.pause_for_cloud(&s, Some(moving(&list, true))).await).await;
    assert_eq!(s.in_cloud(), Some(there()));
    // Told again where it is, as each bridge start may: no change.
    hub.pause_for_cloud(&s, Some(there())).await.unwrap();
    assert_eq!(s.in_cloud(), Some(there()));
}

/// The mover died. The bridge's list decides: a thread for this chat, and it runs there; none,
/// no list or an unreadable one, and it runs here again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_move_that_lost_its_mover_is_decided_by_the_list() {
    let dir = tempfile::tempdir().unwrap();
    let list = dir.path().join("moves.json");
    let entry = |local: &str, place: &str| {
        json!({"chats": {"mv_1": {"chatId": "mv_1", "local": local, "place": place,
            "threadId": "th_1"}}, "offers": {}})
        .to_string()
    };
    for (name, there) in
        [("cloud", true), ("local", false), ("other", false), ("cut", false), ("none", false)]
    {
        let (hub, s) = chat().await;
        hub.prompt(&s, text("hello"), "test", false).await.unwrap();
        let written = match name {
            "cloud" | "local" => entry(&s.id, name),
            "other" => entry("another-chat", "cloud"),
            _ => "{\"chats\": {".to_owned(),
        };
        std::fs::write(&list, written).unwrap();
        if name == "none" {
            std::fs::remove_file(&list).unwrap();
        }
        hub.pause_for_cloud(&s, Some(moving(&list, false))).await.unwrap();
        let answer = hub.prompt(&s, text("go on"), "test", false).await;
        if there {
            refused(&hub, &s, answer).await;
        } else {
            answer.unwrap_or_else(|e| panic!("{name}: answers neither here nor there: {e:?}"));
            assert_eq!(s.in_cloud(), None, "{name}");
        }
    }
}

/// Nobody has to write to the chat for that: the watch frees it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_lost_mover_is_noticed_without_a_prompt() {
    let dir = tempfile::tempdir().unwrap();
    let (hub, s) = chat().await;
    hub.pause_for_cloud(&s, Some(moving(&dir.path().join("none"), false))).await.unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(20), async {
        while s.moving().is_some() {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("the chat stayed frozen");
}

/// A pause without the parameter, as an older bridge sends it, marks nothing; nor does one from
/// another machine, or one whose caller cannot be watched.
#[test]
fn only_a_local_caller_marks_a_chat() {
    let pid = SocketPeer::Pid(std::process::id());
    let there = json!({"sessionId": "s", "inCloud": {"chatId": "mv_1", "threadId": "th_1"}});
    let going = json!({"sessionId": "s", "inCloud": {"list": "/x/moves.json"}});
    assert_eq!(InCloud::asked(&json!({"sessionId": "s"}), true, pid), None);
    assert_eq!(InCloud::asked(&there, false, pid), None);
    assert_eq!(InCloud::asked(&going, true, SocketPeer::Unknown), None);
    assert_eq!(InCloud::asked(&there, true, SocketPeer::Unknown), Some(super::tests::there()));
    assert!(InCloud::asked(&going, true, pid).is_some_and(|m| m.moving()));
}

/// The record a page follows: which chat here shows the thread, once the move names it.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_move_names_the_chat_that_shows_it() {
    let (hub, s) = chat_in_cloud().await;
    let named = json!({"inCloud": {"chatId": "mv_1", "threadId": "th_1", "shownIn": "c-1"}});
    let mark = InCloud::asked(&named, true, SocketPeer::Unknown);
    hub.pause_for_cloud(&s, mark).await.unwrap();
    let events = hub.events(&s.id, 0, 1_000_000).unwrap();
    let told: Vec<_> = events.iter().filter(|e| e.kind == "in_cloud").map(|e| &e.msg).collect();
    assert_eq!(told.len(), 2, "{told:?}");
    assert!(told[0].get("shownIn").is_none(), "{told:?}");
    assert_eq!(told[1]["shownIn"], "c-1", "{told:?}");
    still_away(&hub, &s).await;
}

/// What a chat that never moved pays for the check: 50 runs of a prompt's gate.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_chat_that_never_moved_pays_nothing_measurable() {
    let (hub, s) = chat().await;
    let mut took: Vec<_> = (0..50)
        .map(|_| {
            let began = std::time::Instant::now();
            hub.refuse_in_cloud(&s).unwrap();
            began.elapsed()
        })
        .collect();
    took.sort();
    println!("gate, 50 runs: median {:?}, longest {:?}", took[25], took[49]);
    assert!(took[25] < std::time::Duration::from_millis(5));
}
