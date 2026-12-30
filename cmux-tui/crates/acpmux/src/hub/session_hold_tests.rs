//! A held chat takes no turn for anything but its person (`session_hold.rs`).

use super::*;

/// A hub with one open chat on the stand-in agent, its store in memory.
async fn chat() -> (Arc<Hub>, Arc<Session>) {
    use crate::config::{Config, StoreMode};
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let cfg = json!({"harnesses": {"fake": {"argv": ["python3", fake]}}, "defaultHarness": "fake"});
    let mut cfg: Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    let req = NewRequest { cwd: Some(std::env::temp_dir()), ..NewRequest::default() };
    let session = hub.new_session(req).await.unwrap();
    (hub, session)
}

fn text(t: &str) -> Vec<Value> {
    vec![json!({"type": "text", "text": t})]
}

fn kinds(hub: &Hub, s: &Session, kind: &str) -> usize {
    hub.events(&s.id, 0, 1_000_000).unwrap().iter().filter(|e| e.kind == kind).count()
}

fn notice_opts(id: &str) -> PromptOptions {
    let notice = json!({"sender": "watcher", "severity": "warn", "title": "a merge"});
    PromptOptions {
        prompt_id: Some(id.to_owned()),
        provenance: Some(crate::prompt_provenance::notice(&notice, "chat")),
        ..PromptOptions::default()
    }
}

/// interim-coord's test: a notice to a held chat starts no turn; it waits in the inbox.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_notice_to_a_held_chat_starts_no_turn() {
    let (hub, s) = chat().await;
    let held = hub.set_session_hold(&s, true).await.unwrap();
    assert_eq!(held["held"], true);
    assert!(hub.session_held(&s));

    let receipt = hub.prompt_with(&s, text("merged"), "test", false, notice_opts("n-1")).await;
    let receipt = receipt.unwrap();
    assert_eq!(receipt.pointer("/_meta/acpmux/sessionHeld"), Some(&json!(true)), "{receipt}");
    assert!(s.turn().is_none(), "a turn started in a held chat");
    assert_eq!(kinds(&hub, &s, "user_message"), 0, "the notice reached the agent");
    assert_eq!(kinds(&hub, &s, "inbox"), 1, "the notice is not in the inbox");

    // Another agent's message: held too.
    let opts = PromptOptions {
        prompt_id: Some("a-1".into()),
        agent: Some("lane".into()),
        ..PromptOptions::default()
    };
    let receipt = hub.prompt_with(&s, text("review this"), "acpmux", false, opts).await.unwrap();
    assert_eq!(receipt.pointer("/_meta/acpmux/sessionHeld"), Some(&json!(true)), "{receipt}");
    assert!(s.turn().is_none());
    assert_eq!(kinds(&hub, &s, "user_message"), 0);
    assert_eq!(kinds(&hub, &s, "inbox"), 2);
}

/// The person's own prompt lifts the hold and runs.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_persons_prompt_releases_a_held_chat() {
    let (hub, s) = chat().await;
    hub.set_session_hold(&s, true).await.unwrap();
    let opts = PromptOptions {
        prompt_id: Some("p-1".into()),
        human_authenticated: true,
        ..PromptOptions::default()
    };
    let receipt = hub.prompt_with(&s, text("hi"), "app", false, opts).await.unwrap();
    assert!(receipt.pointer("/_meta/acpmux/sessionHeld").is_none(), "{receipt}");
    assert!(!hub.session_held(&s));
    assert_eq!(kinds(&hub, &s, "user_message"), 1, "the person's prompt did not run");
}

/// `session release` lets agents' messages run again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_released_chat_runs_notices() {
    let (hub, s) = chat().await;
    hub.set_session_hold(&s, true).await.unwrap();
    hub.set_session_hold(&s, false).await.unwrap();
    assert!(!hub.session_held(&s));
    let receipt = hub.prompt_with(&s, text("merged"), "test", false, notice_opts("n-2")).await;
    assert!(receipt.unwrap().pointer("/_meta/acpmux/sessionHeld").is_none());
    assert_eq!(kinds(&hub, &s, "user_message"), 1);
}

/// The fleet hold holds every chat but its allowlist's and refuses new chats outside it, save
/// the person's.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_fleet_hold_keeps_all_but_its_allowlist() {
    let (hub, s) = chat().await;
    let dir = tempfile::tempdir().unwrap();
    hub.fleet_hold.lock().unwrap().path = Some(dir.path().join(FILE));
    assert!(!hub.session_held(&s));
    let name = s.meta().name;

    let set =
        hub.set_fleet_hold(&json!({"on": true, "allow": ["coord*"], "reason": "Leo"})).unwrap();
    assert_eq!(set["held"], 1, "{set}");
    assert!(hub.session_held(&s));
    assert!(hub.fleet_hold_refuses_new(Some("lane-x"), None, false).is_some());
    assert!(hub.fleet_hold_refuses_new(None, None, false).is_some());
    assert!(hub.fleet_hold_refuses_new(Some("coord-2"), None, false).is_none());
    assert!(
        hub.fleet_hold_refuses_new(Some("lane-x"), None, true).is_none(),
        "the person was refused"
    );

    let receipt = hub.prompt_with(&s, text("merged"), "test", false, notice_opts("n-3")).await;
    assert_eq!(receipt.unwrap().pointer("/_meta/acpmux/sessionHeld"), Some(&json!(true)));
    assert_eq!(kinds(&hub, &s, "user_message"), 0);

    hub.set_fleet_hold(&json!({"on": true, "allow": [name]})).unwrap();
    assert!(!hub.session_held(&s), "the allowlisted chat is held");
    hub.set_fleet_hold(&json!({"on": false})).unwrap();
    assert!(hub.fleet_hold_refuses_new(Some("lane-x"), None, false).is_none());
    assert_eq!(hub.set_fleet_hold(&json!({})).unwrap()["fleetHold"]["on"], false);
}

/// `*TERM*` lets any name containing TERM run, in any case: the coordinators' KEEP list
/// (`cloud|hybrid|coord|...`) as allowlist entries.
#[test]
fn a_star_term_star_entry_matches_a_substring_in_any_case() {
    let hold = FleetHold {
        on: true,
        allow: vec!["*cloud*".into(), "lane-*".into(), "exact".into(), "**".into()],
        ..FleetHold::default()
    };
    assert!(hold.allows("gcp-Cloud-sync", ""));
    assert!(hold.allows("cloud", ""));
    assert!(!hold.allows("clou-d", ""));
    assert!(hold.allows("lane-7", ""));
    assert!(!hold.allows("my-lane-7", ""), "a prefix entry matched mid-name");
    assert!(hold.allows("exact", ""));
    assert!(!hold.allows("exactly", ""));
    assert!(!hold.allows("anything", ""), "an empty term let every chat run");
}

/// The person releasing one chat under a fleet hold exempts it until it is held again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn released_under_a_fleet_hold_stays_released() {
    let (hub, s) = chat().await;
    let dir = tempfile::tempdir().unwrap();
    hub.fleet_hold.lock().unwrap().path = Some(dir.path().join(FILE));
    hub.set_fleet_hold(&json!({"on": true})).unwrap();
    hub.release_session_hold_for_person(&s);
    assert!(!hub.session_held(&s));
    hub.set_session_hold(&s, true).await.unwrap();
    assert!(hub.session_held(&s));
}

#[test]
fn allow_adds_and_set_allow_replaces() {
    let s = |v: &[&str]| v.iter().map(|x| (*x).to_owned()).collect::<Vec<String>>();
    let was = s(&["api-overload-survive", "*cloud*"]);
    // `--allow NAME` keeps what was allowed (cosmic-gray 09:04Z: it used to replace the list).
    assert_eq!(
        next_allow(&was, None, &s(&["realtime-sync-rfd", "*cloud*"])),
        s(&["api-overload-survive", "*cloud*", "realtime-sync-rfd"])
    );
    // A bare `hold --fleet` keeps the list.
    assert_eq!(next_allow(&was, None, &[]), was);
    // `--set-allow` replaces, `--allow` adds to it, `--set-allow ''` empties it.
    assert_eq!(next_allow(&was, Some(&s(&["coord*"])), &s(&["x"])), s(&["coord*", "x"]));
    assert_eq!(next_allow(&was, Some(&s(&[""])), &[]), Vec::<String>::new());
}

#[test]
fn a_fleet_hold_lifts_at_its_until_and_an_older_unmarked_one_after_the_default() {
    // 2026-11-25: a leftover fleet hold idled every chat on a host, silently, for good.
    let at = 1_000_000;
    let set = FleetHold {
        on: true,
        at,
        until: Some(at + 60_000),
        by: Some("c".into()),
        ..Default::default()
    };
    assert!(set.active(at + 59_999));
    assert!(!set.active(at + 60_000));
    let never = FleetHold { on: true, at, until: None, by: Some("c".into()), ..Default::default() };
    assert!(never.active(at + 30 * DEFAULT_FOR_MS));
    let older = FleetHold { on: true, at, ..Default::default() };
    assert!(older.active(at + DEFAULT_FOR_MS - 1));
    assert!(!older.active(at + DEFAULT_FOR_MS));
    assert!(!FleetHold { on: false, ..never }.active(at));
}

async fn named(hub: &Arc<Hub>, name: &str) -> Arc<Session> {
    let req = NewRequest {
        cwd: Some(std::env::temp_dir()),
        name: Some(name.to_owned()),
        ..NewRequest::default()
    };
    hub.new_session(req).await.unwrap()
}

fn thaws(hub: &Hub, s: &Session) -> usize {
    hub.events(&s.id, 0, 1_000_000)
        .unwrap()
        .iter()
        .filter(|e| e.kind == "session_hold" && e.msg["by"] == "fleet")
        .count()
}

/// RFD 0177 piece 4: lifting the fleet hold thaws what it froze, in its thaw order, once; a
/// chat held on its own stays held, and one released on its own is not thawed again.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn lifting_the_fleet_hold_thaws_its_chats_in_thaw_order() {
    let (hub, first) = chat().await;
    let dir = tempfile::tempdir().unwrap();
    hub.fleet_hold.lock().unwrap().path = Some(dir.path().join(FILE));
    let coord = named(&hub, "zz-coord").await;
    let lane = named(&hub, "aa-lane").await;
    let own = named(&hub, "own-hold").await;
    let released = named(&hub, "released").await;
    let set = hub
        .set_fleet_hold(&json!({"on": true, "by": "c", "thawOrder": ["*coord*", "aa-*"]}))
        .unwrap();
    assert_eq!(set["fleetHold"]["thawOrder"], json!(["*coord*", "aa-*"]), "{set}");
    hub.set_session_hold(&own, true).await.unwrap();
    hub.release_session_hold_for_person(&released);
    let was = hub.fleet_held_ids();
    assert!(was.contains(&coord.id) && was.contains(&first.id), "{was:?}");
    assert!(!was.contains(&own.id) && !was.contains(&released.id), "{was:?}");

    // A hold that is still on thaws nothing.
    let hold = hub.fleet_hold();
    assert!(hub.thaw_fleet(&was, &hold).is_empty());
    // Re-held with no thawOrder: the order stays.
    hub.set_fleet_hold(&json!({"on": true, "by": "c"})).unwrap();
    assert_eq!(hub.fleet_hold().thaw_order, vec!["*coord*", "aa-*"]);

    let hold = hub.fleet_hold();
    hub.set_fleet_hold(&json!({"on": false})).unwrap();
    let thawed = hub.thaw_fleet(&was, &hold);
    let first_name = first.meta().name;
    assert_eq!(&thawed[..2], ["zz-coord", "aa-lane"], "{thawed:?}");
    assert!(thawed.contains(&first_name), "{thawed:?}");
    assert_eq!(thawed.len(), 3, "{thawed:?}");
    assert!(hub.session_held(&own), "a chat's own hold thawed with the fleet's");
    assert_eq!(thaws(&hub, &own), 0);
    assert_eq!(thaws(&hub, &released), 0, "a chat released on its own was thawed again");
    assert_eq!(thaws(&hub, &coord), 1);
    assert_eq!(thaws(&hub, &lane), 1);
}

/// A read of a fleet hold past its `until` says `on: false` (what `--status` prints), so a reader of the
/// JSON never refuses on a lapsed hold.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_read_of_an_expired_fleet_hold_says_off() {
    let (hub, _s) = chat().await;
    let dir = tempfile::tempdir().unwrap();
    hub.fleet_hold.lock().unwrap().path = Some(dir.path().join(FILE));
    hub.set_fleet_hold(&json!({"on": true, "by": "c", "forMs": 1, "allow": ["x"]})).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(20));
    assert_eq!(hub.set_fleet_hold(&json!({})).unwrap()["fleetHold"]["on"], false);
    hub.set_fleet_hold(&json!({"on": true, "by": "c", "forMs": 60000})).unwrap();
    assert_eq!(hub.set_fleet_hold(&json!({})).unwrap()["fleetHold"]["on"], true);
}

/// A fleet hold thaws at its `until` by itself: the thaw task, not a lane's action.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_fleet_hold_thaws_at_its_until() {
    let (hub, s) = chat().await;
    let dir = tempfile::tempdir().unwrap();
    hub.fleet_hold.lock().unwrap().path = Some(dir.path().join(FILE));
    hub.set_fleet_hold(&json!({"on": true, "by": "c", "forMs": 400})).unwrap();
    assert!(hub.session_held(&s));
    hub.start_fleet_thaw();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while thaws(&hub, &s) == 0 {
        assert!(std::time::Instant::now() < deadline, "the hold lifted but nothing thawed");
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert!(!hub.session_held(&s));
    // Once: the next wakes thaw nothing more.
    hub.fleet_thaw.notify_one();
    tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    assert_eq!(thaws(&hub, &s), 1);
    hub.shutdown.notify_waiters();
}

/// Idle (`tests/daemon_idle.rs`: the daemon's one wake in its sixth window, 60 s after its start):
/// with no fleet hold and its file watched, the thaw task sleeps with no timer; it read the file
/// again every 60 s for a hold another tool might write.
#[test]
fn idle_wake_no_fleet_hold_with_its_file_watched_sleeps_with_no_timer() {
    let now = now_ms();
    assert_eq!(thaw_sleep_ms(&FleetHold::default(), now, true), None);
    let lifted = FleetHold { on: true, until: Some(now - 1), ..Default::default() };
    assert_eq!(thaw_sleep_ms(&lifted, now, true), None, "a hold past its until");
    // Unwatched (the watch could not start, or no kqueue): the bounded look stays.
    assert_eq!(thaw_sleep_ms(&FleetHold::default(), now, false), Some(THAW_POLL_MS));
    // An active hold sleeps to its lift, as before.
    let held = FleetHold { on: true, until: Some(now + 500), ..Default::default() };
    assert_eq!(thaw_sleep_ms(&held, now, true), Some(500));
}

/// A fleet hold another tool writes to the file (no `_acpmux/fleet_hold` call wakes the task) is
/// read at once and thaws at its `until`: before, the task read the file again only after its
/// 60 s sleep.
#[cfg(target_os = "macos")]
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn idle_wake_a_fleet_hold_written_to_its_file_thaws_at_its_until() {
    let (hub, s) = chat().await;
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join(FILE);
    hub.fleet_hold.lock().unwrap().path = Some(file.clone());
    hub.start_fleet_thaw();
    tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    let until = now_ms() + 1500;
    let hold = FleetHold {
        on: true,
        until: Some(until),
        by: Some("t".into()),
        at: now_ms(),
        ..Default::default()
    };
    let tmp = file.with_extension("json.tmp");
    std::fs::write(&tmp, serde_json::to_vec(&hold).unwrap()).unwrap();
    std::fs::rename(&tmp, &file).unwrap();
    assert!(hub.session_held(&s));
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while thaws(&hub, &s) == 0 {
        assert!(
            std::time::Instant::now() < deadline,
            "a hold written to the file was not read until the thaw task's next timed look"
        );
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    }
    assert!(!hub.session_held(&s));
    hub.shutdown.notify_waiters();
}

#[test]
fn thaw_rank_follows_the_first_matching_entry() {
    let hold =
        FleetHold { thaw_order: vec!["*coord*".into(), "lane-*".into()], ..Default::default() };
    assert_eq!(hold.thaw_rank("sr2-Coord", ""), 0);
    assert_eq!(hold.thaw_rank("lane-coord", ""), 0);
    assert_eq!(hold.thaw_rank("lane-7", ""), 1);
    assert_eq!(hold.thaw_rank("other", ""), 2);
}

/// A stopped chat stays stopped: held at its stop, a notice reopens nothing, and opening it in
/// the app keeps the hold (stopped chats ran again within the hour).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_stopped_chat_stays_stopped() {
    let (hub, s) = chat().await;
    hub.kill(&s, false).await.unwrap();
    hub.hold_stopped(&s).await;
    assert!(hub.session_held(&s));
    hub.release_for_view(&s);
    assert!(hub.session_held(&s), "opening a stopped chat lifted its hold");
    // Refused while its close settles, or kept in the inbox once held: either way no turn.
    let receipt = hub.prompt_with(&s, text("merged"), "test", false, notice_opts("n-s")).await;
    if let Ok(receipt) = &receipt {
        assert_eq!(receipt.pointer("/_meta/acpmux/sessionHeld"), Some(&json!(true)), "{receipt}");
    }
    // After the close settles (a later start attempt clears `closing`), a notice is held.
    s.closing.store(false, std::sync::atomic::Ordering::SeqCst);
    let receipt = hub.prompt_with(&s, text("merged"), "test", false, notice_opts("n-t")).await;
    if let Ok(receipt) = &receipt {
        assert_eq!(receipt.pointer("/_meta/acpmux/sessionHeld"), Some(&json!(true)), "{receipt}");
    }
    assert!(s.turn().is_none(), "a notice started a turn in a stopped chat");
    assert_eq!(s.status(), SessionStatus::Closed, "a notice reopened a stopped chat");
    assert_eq!(kinds(&hub, &s, "reopened"), 0);
}

/// Opening an open held chat in the app still lifts its hold, as before.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn opening_an_open_held_chat_releases_it() {
    let (hub, s) = chat().await;
    hub.set_session_hold(&s, true).await.unwrap();
    hub.release_for_view(&s);
    assert!(!hub.session_held(&s));
}

/// The app warms the chats it restores at launch, and an Ollama chat's agent starts Ollama: a
/// relaunch of the app started a server nobody had asked for (2026-12-24).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_warm_starts_no_ollama_chat() {
    let fake = crate::manifest_path("/tests/fake_agent.py");
    let profile = |family: &str| json!({"argv": ["python3", fake], "family": family});
    let cfg = json!({"harnesses": {"ollama": profile("ollama"), "fake": profile("fake")}});
    let mut cfg: crate::config::Config = serde_json::from_value(cfg).unwrap();
    cfg.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&cfg.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(cfg, store);
    for (harness, warms) in [("fake", true), ("ollama", false)] {
        let folder = tempfile::tempdir().unwrap();
        let req = NewRequest {
            cwd: Some(folder.path().to_path_buf()),
            harness: Some(harness.to_owned()),
            ..NewRequest::default()
        };
        let s = hub.new_session(req).await.unwrap();
        let ask = std::slice::from_ref(&s.id);
        assert_eq!(hub.warm_sessions(ask, 4, false, true).await.len(), 1, "{harness} runs");
        let child = s.child.lock().await.take().expect("its agent runs");
        child.kill().await;
        let warmed = hub.warm_sessions(ask, 4, false, true).await;
        assert_eq!(!warmed.is_empty(), warms, "{harness}");
        assert_eq!(s.child.lock().await.is_some(), warms, "{harness}");
    }
}

/// A warm starts no stopped chat: `_acpmux/warm` reopened one a second after its stop.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_warm_starts_no_stopped_chat() {
    let (hub, s) = chat().await;
    hub.kill(&s, false).await.unwrap();
    hub.hold_stopped(&s).await;
    let warmed = hub.warm_sessions(std::slice::from_ref(&s.id), 4, false, true).await;
    assert!(warmed.is_empty(), "{warmed:?}");
    assert_eq!(s.status(), SessionStatus::Closed, "a warm reopened a stopped chat");
}

/// `harness:codex` lets every Codex chat run and start under a fleet hold, whatever its name,
/// and holds the rest. Leo, 2026-12-08: "the codexes can continue".
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_harness_entry_lets_that_family_run_and_start() {
    let (hub, s) = chat().await;
    let dir = tempfile::tempdir().unwrap();
    hub.fleet_hold.lock().unwrap().path = Some(dir.path().join(FILE));
    let family = s.read_meta(|m| m.family.clone().unwrap_or_else(|| m.harness.clone()));

    hub.set_fleet_hold(&json!({"on": true, "allow": ["harness:codex"]})).unwrap();
    assert!(hub.fleet_hold_refuses_new(Some("prism-dogfood-1"), Some("codex"), false).is_none());
    assert!(hub.fleet_hold_refuses_new(Some("prism-dogfood-1"), Some("Codex"), false).is_none());
    assert!(hub.fleet_hold_refuses_new(Some("prism-dogfood-1"), Some("claude"), false).is_some());
    assert!(hub.fleet_hold_refuses_new(Some("prism-dogfood-1"), None, false).is_some());
    assert!(
        hub.fleet_hold_refuses_new(Some("harness:codex"), Some("claude"), false).is_some(),
        "a chat named like the entry passed as if it were the family"
    );
    assert_eq!(hub.session_held(&s), !family.eq_ignore_ascii_case("codex"));

    hub.set_fleet_hold(&json!({"on": true, "allow": [format!("harness:{family}")]})).unwrap();
    assert!(!hub.session_held(&s), "a chat of the allowed family stayed held");
    assert!(!hub.fleet_held_ids().contains(&s.id));
}

#[test]
fn a_harness_entry_never_matches_by_name() {
    let hold = FleetHold { on: true, allow: vec!["harness:codex".into()], ..FleetHold::default() };
    assert!(!hold.allows("harness:codex", ""));
    assert!(!hold.allows("codex", ""));
    assert!(hold.admits("lane-1", "", Some("codex")));
    assert!(!hold.admits("lane-1", "", Some("claude")));
    assert!(!hold.admits("lane-1", "", None));
    assert!(
        !FleetHold { on: true, allow: vec!["harness:".into()], ..FleetHold::default() }
            .allows_family("")
    );
}
