use super::super::list_guard::BuiltRow;
use super::*;
use serde_json::json;

fn meta(id: &str, name: &str, updated: u64) -> SessionMeta {
    serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": name, "harness": "claude",
        "cwd": "/tmp", "status": "closed", "createdAt": 1, "updatedAt": updated
    }))
    .unwrap()
}

/// A hub with eviction after 1 ns and `n` closed chats, stored and in memory, none held.
fn hub_with(n: usize) -> Arc<Hub> {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));
    for i in 0..n {
        let meta = meta(&format!("s{i}"), &format!("chat-{i}"), 10 + i as u64);
        hub.store.save(&meta).unwrap();
        drop(hub.insert_test_session(meta));
    }
    hub.warm_list_order_for_test();
    std::thread::sleep(std::time::Duration::from_millis(2));
    for i in 0..n {
        let id = format!("s{i}");
        let why = hub.kept_for_test(&id);
        assert!(why.is_none(), "{id} would stay in memory: {why:?}");
    }
    hub
}

impl Hub {
    /// Why chat `id` stays in memory now, evicting nothing.
    fn kept_for_test(&self, id: &str) -> Option<&'static str> {
        let after = u64::try_from(self.evicted.after()?.as_nanos()).unwrap_or(u64::MAX);
        let session = self.sessions.lock().unwrap().get(id).cloned()?;
        self.kept_because(&session, self.clock_now(), after)
    }
}

fn page(hub: &Hub) -> Vec<String> {
    let (rows, _) = hub.session_page_rows(&json!({"limit": 50}), false).unwrap();
    rows.iter()
        .map(|row| match row {
            BuiltRow::Tree(value) => value.to_string(),
            BuiltRow::Peer(text, _) => text.to_string(),
        })
        .collect()
}

fn in_map(hub: &Hub, id: &str) -> bool {
    hub.sessions.lock().unwrap().contains_key(id)
}

#[tokio::test]
async fn an_evicted_chat_lists_as_it_did_and_counts_as_a_chat() {
    let hub = hub_with(4);
    let before = page(&hub);
    let whole = hub.session_list_text(&json!({}), false, true, usize::MAX).unwrap();
    assert_eq!(hub.evict_now_for_test("s0"), None, "s0 leaves memory");
    assert_eq!(hub.evict_idle_chats(), 3);
    assert!(!in_map(&hub, "s1"));
    assert_eq!(hub.session_count(), 4);
    assert_eq!(page(&hub), before, "the first page reads the same");
    assert_eq!(
        hub.session_list_text(&json!({}), false, true, usize::MAX).unwrap(),
        whole,
        "the whole list reads the same"
    );
    assert_eq!(hub.eviction_counts(), (4, 4, 0));
    assert_eq!(hub.evict_now_for_test("s0"), None, "an evicted chat is not in the map");
}

#[tokio::test]
async fn a_read_by_id_brings_an_evicted_chat_back_with_its_metadata() {
    let hub = hub_with(2);
    let kept = hub.session_get("s0").unwrap().meta();
    hub.evict_idle_chats();
    assert!(!in_map(&hub, "s0"));
    let back = hub.session_get("s0").expect("rehydrated");
    assert!(in_map(&hub, "s0"));
    assert_eq!(back.meta().name, kept.name);
    assert_eq!(back.meta().updated_at, kept.updated_at);
    assert!(!hub.evicted.contains("s0"));
    assert!(hub.evicted.contains("s1"), "only the chat read comes back");
    assert_eq!(hub.eviction_counts(), (1, 2, 1));
    assert!(hub.session_get("nope").is_none());
}

#[tokio::test]
async fn a_resolve_by_name_brings_an_evicted_chat_back() {
    let hub = hub_with(3);
    hub.evict_idle_chats();
    let found = hub.resolve_here("chat-2").expect("resolved by name");
    assert_eq!(found.id, "s2");
    assert!(in_map(&hub, "s2"));
}

#[tokio::test]
async fn a_held_chat_stays_in_memory() {
    let hub = hub_with(2);
    let held = hub.session_get("s0").unwrap();
    assert_eq!(hub.evict_idle_chats(), 1);
    assert!(in_map(&hub, "s0"), "a handle somebody holds keeps its chat");
    assert!(!in_map(&hub, "s1"));
    drop(held);
    assert_eq!(hub.evict_idle_chats(), 1);
    assert!(!in_map(&hub, "s0"));
}

#[tokio::test]
async fn eviction_set_off_evicts_nothing_and_spares_an_attached_chat() {
    let hub = hub_with(2);
    hub.evicted.set_after(None);
    assert_eq!(hub.evict_idle_chats(), 0);
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));
    hub.session_get("s0").unwrap().attached.fetch_add(1, Ordering::SeqCst);
    assert_eq!(hub.evict_idle_chats(), 1);
    assert!(in_map(&hub, "s0"));
}

#[tokio::test]
async fn the_kept_order_matches_a_sort_after_evictions_and_rehydrates() {
    let hub = hub_with(5);
    let want = hub.kept_order_for_test();
    hub.evict_idle_chats();
    assert_eq!(hub.kept_order_for_test(), want);
    drop(hub.session_get("s3"));
    assert_eq!(hub.kept_order_for_test(), want);
}

#[tokio::test]
async fn a_replay_or_newest_window_brings_an_evicted_chat_back() {
    let hub = hub_with(2);
    hub.evict_idle_chats();
    assert!(!in_map(&hub, "s0") && !in_map(&hub, "s1"));
    hub.scan_events("s0", 0, &mut |_| true).unwrap();
    assert!(in_map(&hub, "s0"), "a replay reads it through its session (a cold log warms first)");
    hub.newest_window("s1", 400).unwrap();
    assert!(in_map(&hub, "s1"), "so does the open's newest window");
}

#[tokio::test]
async fn an_evicted_chat_counts_live_or_closed_as_it_did_in_memory() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));
    for (i, status) in ["closed", "idle", "closed"].into_iter().enumerate() {
        let mut meta = meta(&format!("s{i}"), &format!("chat-{i}"), 10 + i as u64);
        meta.status = serde_json::from_value(json!(status)).unwrap();
        hub.store.save(&meta).unwrap();
        let session = hub.insert_test_session(meta);
        // An idle chat with no agent is hibernated (`idle.rs`).
        session.hibernated_at.store(1, Ordering::SeqCst);
    }
    hub.warm_list_order_for_test();
    std::thread::sleep(std::time::Duration::from_millis(2));
    let before = hub.session_counts();
    assert_eq!(before, (3, 1), "one idle chat, two closed");
    assert_eq!(hub.evict_idle_chats(), 3, "{:?}", hub.kept_for_test("s1"));
    assert_eq!(hub.session_counts(), before, "the hidden closed count does not move");
    assert_eq!(hub.eviction_counts(), (3, 3, 0));
}

/// A chat past its deadline that stays (held here) must not leave the reaper a deadline in the
/// past: it would wake at once, find it kept, and loop (98% CPU idle in the n=100 bench).
#[tokio::test]
async fn a_kept_chat_past_its_deadline_is_retried_later_not_at_once() {
    let hub = hub_with(1);
    let after = std::time::Duration::from_millis(1);
    hub.evicted.set_after(Some(after));
    let held = hub.session_get("s0").unwrap();
    std::thread::sleep(std::time::Duration::from_millis(5));
    let now = std::time::Duration::from_nanos(hub.clock_now());
    let due = std::time::Duration::from_nanos(held.last_active.load(Ordering::SeqCst)) + after;
    assert!(due < now, "s0 is past its deadline");
    assert_eq!(hub.evict_idle_chats(), 0, "the handle keeps it");
    let next = hub.next_evict_deadline().expect("a candidate");
    assert!(next > now, "a kept chat's retry is in the future: {next:?} <= {now:?}");
    drop(held);
    // Tried and kept: it waits out one idle period before the next try.
    std::thread::sleep(after * 2);
    assert_eq!(hub.evict_idle_chats(), 1);
}

/// More kept chats than one pass takes (n=1,000 bench: 98.8% CPU, 374 wakeups/s idle): a pass
/// whose chats all stayed must not ask for another at once, and the next pass reaches the chats
/// behind them instead of trying the same kept ones again.
#[tokio::test]
async fn a_full_batch_of_kept_chats_neither_spins_the_reaper_nor_starves_the_rest() {
    let n = EVICT_AT_ONCE + 40;
    let hub = hub_with(n);
    let after = std::time::Duration::from_millis(50);
    hub.evicted.set_after(Some(after));
    std::thread::sleep(after * 2);
    // Every chat is held but the last 40, which the first pass may never reach.
    let mut ids: Vec<String> = hub.session_handles().iter().map(|s| s.id.clone()).collect();
    ids.sort();
    let held: Vec<_> =
        ids.iter().take(EVICT_AT_ONCE).map(|id| hub.session_get(id).unwrap()).collect();
    let first = hub.evict_idle_chats();
    assert!(
        !hub.evicted.more_due.load(Ordering::Relaxed),
        "a pass that left chats behind is not 'more due'"
    );
    let now = std::time::Duration::from_nanos(hub.clock_now());
    let next = hub.next_evict_deadline().expect("candidates");
    assert!(next > now, "no deadline in the past: {next:?} <= {now:?}");
    // The next pass comes after the held chats are due again (a slow host): the chats it never
    // tried still go first.
    std::thread::sleep(after * 2);
    let second = hub.evict_idle_chats();
    assert_eq!(first + second, 40, "the unheld chats all leave within two passes");
    assert_eq!(hub.eviction_counts().0, 40);
    drop(held);
}

/// An idle chat's inbound loop runs as long as the chat (it ends at a close): it held two strong
/// handles, so no idle chat that ever started could leave ("held elsewhere (4 handles)" for every
/// chat at n=1,000). It holds the chat weakly between items now, and ends once the chat leaves.
#[tokio::test]
async fn an_idle_chat_with_its_inbound_loop_running_leaves_memory() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));
    let mut meta = meta("s0", "chat-0", 10);
    meta.status = serde_json::from_value(json!("idle")).unwrap();
    hub.store.save(&meta).unwrap();
    let session = hub.insert_test_session(meta);
    session.hibernated_at.store(1, Ordering::SeqCst);
    hub.spawn_inbound_loop(&session).await;
    // Let the loop start and park on its receiver.
    for _ in 0..20 {
        tokio::task::yield_now().await;
    }
    assert!(session.inbound_rx().lock().await.is_none(), "the loop holds the receiver");
    let weak = Arc::downgrade(&session);
    drop(session);
    hub.warm_list_order_for_test();
    tokio::time::sleep(std::time::Duration::from_millis(2)).await;
    assert_eq!(hub.evict_now_for_test("s0"), None, "the inbound loop does not keep it");
    for _ in 0..20 {
        tokio::task::yield_now().await;
    }
    assert!(weak.upgrade().is_none(), "nothing holds the evicted session, its loop ended");
    let back = hub.session_get("s0").expect("rehydrated");
    assert!(back.inbound_rx().lock().await.is_some(), "a new start spawns its loop again");
}

/// An item queued for the inbound loop keeps its chat: it is still to be handled.
#[tokio::test]
async fn a_chat_with_an_inbound_item_queued_stays() {
    let hub = hub_with(1);
    let session = hub.session_get("s0").unwrap();
    let extra = session.inbound_tx().clone();
    drop(session);
    assert_eq!(hub.kept_for_test("s0"), Some("inbound"), "a second sender is a producer");
    drop(extra);
    assert_eq!(hub.kept_for_test("s0"), None);
}

/// An evicted chat holds its keys and its rows packed against a shared row, not its metadata
/// and two whole rows: at n=1,000 that came to 27 kB a chat, about what its session held.
#[tokio::test]
async fn an_evicted_row_holds_a_fraction_of_its_rows_and_reads_back_whole() {
    let hub = hub_with(20);
    let texts: Vec<(Arc<str>, Arc<str>)> = (0..20)
        .map(|i| {
            let session = hub.session_get(&format!("s{i}")).unwrap();
            (hub.own_row_text(&session, false), hub.own_row_text(&session, true))
        })
        .collect();
    std::thread::sleep(std::time::Duration::from_millis(2));
    assert_eq!(hub.evict_idle_chats(), 20);
    for (i, (list, full)) in texts.iter().enumerate() {
        let row = hub.evicted.get(&format!("s{i}")).unwrap();
        assert_eq!(row.row_text(false), *list, "s{i}'s list row reads back whole");
        assert_eq!(row.row_text(true), *full, "s{i}'s full row reads back whole");
        assert_eq!(row.keys.name, format!("chat-{i}"));
        let whole = list.len() + full.len();
        assert!(row.rows_held() * 4 < whole, "s{i} holds {} of {whole} bytes", row.rows_held());
    }
}

/// The cap alone (no idle period): `hub_with` made the chats, then eviction by idle time is off.
fn capped(n: usize, cap: usize) -> Arc<Hub> {
    let hub = hub_with(n);
    hub.evicted.set_after(None);
    hub.evicted.set_cap(Some(cap));
    hub
}

fn resident(hub: &Hub) -> usize {
    hub.sessions.lock().unwrap().len()
}

#[tokio::test]
async fn a_cap_of_10_with_50_idle_chats_leaves_10_resident() {
    let hub = capped(50, 10);
    assert_eq!(hub.evict_idle_chats(), 0, "no idle period: that pass leaves them");
    assert_eq!(hub.evict_over_cap(), 40);
    assert_eq!(resident(&hub), 10);
    assert_eq!(hub.eviction_counts().0, 40);
    assert_eq!(hub.evict_over_cap(), 0, "at the cap nothing more leaves");
    // Off by default: with no cap nothing leaves.
    hub.evicted.set_cap(None);
    assert_eq!(hub.evict_over_cap(), 0);
}

#[tokio::test]
async fn the_cap_takes_the_least_recently_used_first() {
    let hub = capped(12, 10);
    // s0 and s1 were used last.
    let now = hub.clock_now();
    for id in ["s0", "s1"] {
        hub.session_get(id).unwrap().last_active.store(now + 1_000_000_000, Ordering::SeqCst);
    }
    assert_eq!(hub.evict_over_cap(), 2);
    assert!(in_map(&hub, "s0") && in_map(&hub, "s1"));
    assert_eq!(resident(&hub), 10);
}

#[tokio::test]
async fn a_busy_chat_is_never_evicted_for_the_cap() {
    let hub = capped(20, 5);
    // Ten chats a client is attached to: the oldest, so the first the cap would take.
    let held: Vec<_> = (0..10).map(|i| format!("s{i}")).collect();
    for id in &held {
        hub.session_get(id).unwrap().attached.fetch_add(1, Ordering::SeqCst);
    }
    hub.evict_over_cap();
    for id in &held {
        assert!(in_map(&hub, id), "{id} is attached and stays");
    }
    assert_eq!(resident(&hub), 10, "over the cap while ten are held; the rest left");
    assert_eq!(hub.evict_over_cap(), 0);
}

#[tokio::test]
async fn a_chat_evicted_for_the_cap_and_touched_comes_back_whole() {
    let hub = capped(5, 1);
    let before: Vec<_> = (0..5)
        .map(|i| {
            let s = hub.session_get(&format!("s{i}")).unwrap();
            (hub.own_row_text(&s, false), hub.own_row_text(&s, true))
        })
        .collect();
    assert_eq!(hub.evict_over_cap(), 4);
    let gone = (0..5).map(|i| format!("s{i}")).find(|id| !in_map(&hub, id)).unwrap();
    let i: usize = gone[1..].parse().unwrap();
    let session = hub.session_get(&gone).expect("rehydrates");
    assert_eq!(session.read_meta(|m| m.name.clone()), format!("chat-{i}"));
    assert_eq!(hub.own_row_text(&session, false), before[i].0);
    assert_eq!(hub.own_row_text(&session, true), before[i].1);
    let (samples, p50, p99) = hub.evicted.rehydrate_quantiles();
    assert_eq!(samples, 1, "its rehydrate was timed");
    assert!(p50 > 0 && p99 >= p50);
}

/// Unset, eviction runs at its default period; 0 turns it off; a number sets the period.
#[test]
fn eviction_is_on_by_default_and_0_turns_it_off() {
    assert_eq!(evict::evict_idle_secs(None), evict::DEFAULT_EVICT_IDLE_SECS);
    assert_eq!(evict::DEFAULT_EVICT_IDLE_SECS, 600);
    assert_eq!(evict::evict_idle_secs(Some("0")), 0);
    assert_eq!(evict::evict_idle_secs(Some(" 30 ")), 30);
    assert_eq!(evict::evict_idle_secs(Some("soon")), evict::DEFAULT_EVICT_IDLE_SECS);
    assert_eq!(evict::evict_idle_secs(Some("")), evict::DEFAULT_EVICT_IDLE_SECS);
}

/// A chat in a turn, with an agent awake, or used within the period never leaves memory; the
/// rest leave and come back whole.
#[tokio::test]
async fn a_chat_in_a_turn_awake_or_recent_stays() {
    let hub = hub_with(3);
    let s0 = hub.session_get("s0").unwrap();
    s0.harness_turn.store(true, Ordering::SeqCst);
    drop(s0);
    std::thread::sleep(std::time::Duration::from_millis(2));
    assert_eq!(hub.kept_for_test("s0"), Some("harness turn"));
    // A ready chat: its agent up, not hibernated.
    let mut ready = meta("r0", "ready-0", 50);
    ready.status = SessionStatus::Ready;
    hub.store.save(&ready).unwrap();
    drop(hub.insert_test_session(ready));
    std::thread::sleep(std::time::Duration::from_millis(2));
    assert_eq!(hub.kept_for_test("r0"), Some("awake"), "a ready chat has an agent");
    hub.evicted.set_after(Some(std::time::Duration::from_secs(600)));
    hub.touch(&hub.session_get("s2").unwrap());
    assert_eq!(hub.kept_for_test("s2"), Some("recently active"));
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));
    std::thread::sleep(std::time::Duration::from_millis(2));
    assert_eq!(hub.evict_idle_chats(), 2, "s1 and s2 leave");
    assert!(in_map(&hub, "s0") && in_map(&hub, "r0"));
    assert!(!in_map(&hub, "s1") && !in_map(&hub, "s2"));
    let back = hub.session_get("s2").expect("rehydrated");
    assert_eq!(back.meta().name, "chat-2", "it comes back whole");
}

#[tokio::test]
async fn held_batch_retries_only_untried_overflow_before_the_idle_period() {
    let hub = hub_with(EVICT_AT_ONCE + 1);
    hub.evicted.set_cap(None);
    let clock = crate::clock::ManualClock::new();
    hub.set_clock(clock.clone());
    let after = std::time::Duration::from_secs(DEFAULT_EVICT_IDLE_SECS);
    hub.evicted.set_after(Some(after));
    clock.advance(after * 2);
    let now = std::time::Duration::from_nanos(hub.clock_now());
    let held = hub.session_handles();
    assert_eq!(hub.evict_idle_chats(), 0);
    assert_eq!(hub.next_evict_deadline(), Some(now + CAP_LOOK));
    drop(held);
    clock.advance(CAP_LOOK);
    assert_eq!(hub.evict_idle_chats(), 1);
    assert_eq!(hub.next_evict_deadline(), Some(now + after));
    clock.advance(after - CAP_LOOK);
    assert_eq!(hub.evict_idle_chats(), EVICT_AT_ONCE);
    assert_eq!(hub.next_evict_deadline(), None);
}

/// A count or a new name reads the tier with the map unlocked: held across the tier's lock, every
/// reader of the map (a send's resolve, a delivery's `session_get`) waited behind each resolve's
/// scan of the tier, and a starved daemon answered no `send` for 20 s (a delivery probe, 2026-12-15).
#[tokio::test]
async fn a_count_or_a_new_name_never_holds_the_map_while_it_waits_for_the_tier() {
    let hub = hub_with(2);
    assert_eq!(hub.evict_now_for_test("s0"), None, "s0 leaves memory");
    for read in ["count", "name"] {
        let tier = hub.evicted.lock();
        let reader = {
            let hub = hub.clone();
            std::thread::spawn(move || match read {
                "count" => hub.session_count().to_string(),
                _ => hub.unique_name("claude"),
            })
        };
        // Long enough for the reader to reach the tier's lock and wait there.
        std::thread::sleep(std::time::Duration::from_millis(200));
        let map_free = hub.sessions.try_lock().is_ok();
        drop(tier);
        let answer = reader.join().unwrap();
        assert!(map_free, "the {read} read held the map while it waited for the tier");
        if read == "count" {
            assert_eq!(answer, "2", "the evicted chat still counts");
        }
    }
}

#[tokio::test]
async fn evicting_a_session_forgets_bridge_delivered_ids() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));
    let id = "evict-bridge-delivered-ids";
    let m = meta(id, "chat-evict-bridge", 10);
    hub.store.save(&m).unwrap();
    drop(hub.insert_test_session(m));
    hub.warm_list_order_for_test();
    std::thread::sleep(std::time::Duration::from_millis(2));
    super::super::bridge::delivered_ids()
        .entry(id.to_owned())
        .or_default()
        .insert("p-evict".to_owned());

    assert_eq!(hub.evict_now_for_test(id), None, "evictable session leaves memory");
    assert!(
        !super::super::bridge::delivered_ids().contains_key(id),
        "evicting an idle session must drop its cached bridge delivered ids"
    );
}

#[tokio::test]
async fn evicting_a_session_releases_store_parts_memo_handles() {
    let dir = tempfile::tempdir().unwrap();
    let local = crate::store::LocalStore::new(dir.path().to_path_buf(), 1 << 20).unwrap();
    let hub = Hub::new(Config::default(), Box::new(local));
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));

    let id = "evict-store-parts-handles";
    let mut m = meta(id, "chat-evict-parts", 10);
    m.available_commands = Some(serde_json::json!({"uniqueEvictCommands": id}).into());
    m.tools.rows = vec![crate::store::ToolRow {
        id: format!("tool-{id}"),
        name: format!("tool-name-{id}"),
        kind: "mcp".into(),
        source: "mcp".into(),
        enabled: true,
        can_toggle: true,
        status: None,
    }]
    .into();
    let cmds_weak = m.available_commands.as_ref().unwrap().downgrade();
    let rows_weak = m.tools.rows.downgrade();

    hub.store.save(&m).unwrap();
    drop(hub.insert_test_session(m));
    hub.warm_list_order_for_test();
    std::thread::sleep(std::time::Duration::from_millis(2));

    assert_eq!(
        cmds_weak.strong_count(),
        2,
        "before eviction: 1 handle in Session + 1 handle in PartsMemo"
    );
    assert_eq!(
        rows_weak.strong_count(),
        2,
        "before eviction: 1 handle in Session + 1 handle in PartsMemo"
    );

    assert_eq!(hub.evict_now_for_test(id), None, "evictable session leaves memory");
    assert_eq!(
        cmds_weak.strong_count(),
        0,
        "evicting a session must release its SharedValue commands handle from PartsMemo"
    );
    assert_eq!(
        rows_weak.strong_count(),
        0,
        "evicting a session must release its SharedRows tool handle from PartsMemo"
    );
}

#[tokio::test]
async fn evicting_a_session_drops_closed_summary_and_live_row_caches() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));

    let closed_meta = meta("c0", "closed-0", 10);
    let mut idle_meta = meta("i0", "idle-0", 20);
    idle_meta.status = SessionStatus::Idle;
    hub.store.save(&closed_meta).unwrap();
    hub.store.save(&idle_meta).unwrap();
    let closed_session = hub.insert_test_session(closed_meta);
    let idle_session = hub.insert_test_session(idle_meta);
    hub.warm_list_order_for_test();

    // Populate both closed_summary_cache and live_row_cache (list + full forms).
    let _ = hub.own_row_text(&closed_session, false);
    let _ = hub.own_row_text(&closed_session, true);
    let _ = hub.own_row_text(&idle_session, false);
    let _ = hub.own_row_text(&idle_session, true);
    assert!(hub.closed_summary_cache.lock().unwrap().contains_key("c0"));
    assert!(hub.closed_summary_cache.lock().unwrap().kept().1 > 0);
    assert!(hub.live_row_cache.lock().unwrap().contains_key("i0"));
    drop(closed_session);
    drop(idle_session);

    std::thread::sleep(std::time::Duration::from_millis(2));
    assert_eq!(hub.evict_idle_chats(), 2, "both closed and idle chats leave memory");
    assert!(
        !hub.closed_summary_cache.lock().unwrap().contains_key("c0"),
        "evicting a closed chat must drop its uncompressed closed_summary_cache rows"
    );
    assert_eq!(
        hub.closed_summary_cache.lock().unwrap().kept(),
        (0, 0),
        "closed_summary_cache byte/form counters must drop to 0 after eviction"
    );
    assert!(
        !hub.live_row_cache.lock().unwrap().contains_key("i0"),
        "evicting an idle chat must drop its live_row_cache rows"
    );
}

#[tokio::test]
async fn idle_without_hibernation_closed_moved_to_and_closed_watching_evict_while_active_stay() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    hub.evicted.set_after(Some(std::time::Duration::from_nanos(1)));

    // 1. Idle chat with hibernated_at == 0 (e.g. restored after restart without a live host)
    let mut idle_unhib = meta("idle-unhib", "idle-unhib", 10);
    idle_unhib.status = SessionStatus::Idle;
    hub.store.save(&idle_unhib).unwrap();
    drop(hub.insert_test_session(idle_unhib));

    // 2. Closed moved-away chat (`meta.moved_to.is_some()` sets `session.moving = Some(MOVED_AWAY)`)
    let mut moved_closed = meta("moved-closed", "moved-closed", 20);
    moved_closed.moved_to = Some(json!({"host": "other-host"}).into());
    hub.store.save(&moved_closed).unwrap();
    drop(hub.insert_test_session(moved_closed));

    // 3. In-flight move (`session.moving.is_some()`, `meta.moved_to.is_none()`) must STAY
    let in_flight = meta("moving-live", "moving-live", 30);
    hub.store.save(&in_flight).unwrap();
    {
        let s = hub.insert_test_session(in_flight);
        *s.moving.lock().unwrap() = Some("transfer-in-flight".into());
    }

    // 4. Closed chat with stale `meta.watching` must EVICT (`watch_tick` never watches closed)
    let mut closed_watch = meta("closed-watch", "closed-watch", 40);
    closed_watch.watching = Some(
        serde_json::from_value(json!({
            "family": "claude",
            "file": "/tmp/nonexistent-watch.jsonl",
            "offset": 0
        }))
        .unwrap(),
    );
    hub.store.save(&closed_watch).unwrap();
    drop(hub.insert_test_session(closed_watch));

    // 5. Open idle chat with active `meta.watching` must STAY
    let mut open_watch = meta("open-watch", "open-watch", 50);
    open_watch.status = SessionStatus::Idle;
    open_watch.watching = Some(
        serde_json::from_value(json!({
            "family": "claude",
            "file": "/tmp/nonexistent-open-watch.jsonl",
            "offset": 0
        }))
        .unwrap(),
    );
    hub.store.save(&open_watch).unwrap();
    drop(hub.insert_test_session(open_watch));

    hub.warm_list_order_for_test();
    std::thread::sleep(std::time::Duration::from_millis(2));

    assert_eq!(hub.kept_for_test("idle-unhib"), None);
    assert_eq!(hub.kept_for_test("moved-closed"), None);
    assert_eq!(hub.kept_for_test("moving-live"), Some("moving"));
    assert_eq!(hub.kept_for_test("closed-watch"), None);
    assert_eq!(hub.kept_for_test("open-watch"), Some("watching"));

    assert_eq!(hub.evict_idle_chats(), 3);
    assert!(!in_map(&hub, "idle-unhib"));
    assert!(!in_map(&hub, "moved-closed"));
    assert!(!in_map(&hub, "closed-watch"));
    assert!(in_map(&hub, "moving-live"));
    assert!(in_map(&hub, "open-watch"));

    // Rehydrating the moved-away chat restores its `moving` freeze identically from metadata.
    let rehydrated = hub.session_get("moved-closed").expect("rehydrated moved chat");
    assert!(rehydrated.moving().is_some(), "moved_to freeze must survive eviction/rehydration");
}

#[tokio::test]
async fn startup_stale_sessions_evict_after_logs_ready_without_waiting_full_idle_period() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    let clock = crate::clock::ManualClock::new();
    hub.set_clock(clock.clone());
    let after = std::time::Duration::from_secs(DEFAULT_EVICT_IDLE_SECS);
    hub.evicted.set_after(Some(after));
    // Simulate deferred startup while logs are still loading.
    hub.logs_ready.send_replace(false);
    clock.advance(std::time::Duration::from_secs(5));

    let now_ms = crate::store::now_ms();
    let old_updated = now_ms.saturating_sub(DEFAULT_EVICT_IDLE_SECS * 1000 + 60_000);
    let stale_meta = meta("stale-0", "stale-0", old_updated);
    let touched_meta = meta("stale-touched", "stale-touched", old_updated);
    let fresh_meta = meta("fresh-0", "fresh-0", now_ms);
    hub.store.save(&stale_meta).unwrap();
    hub.store.save(&touched_meta).unwrap();
    hub.store.save(&fresh_meta).unwrap();

    hub.install_stored_session(stale_meta, true, false, true);
    hub.install_stored_session(touched_meta, true, false, true);
    hub.install_stored_session(fresh_meta, true, false, true);
    hub.warm_list_order_for_test();

    // Touching a startup-stale session grants it a fresh idle grace window.
    let touched = hub.session_get("stale-touched").unwrap();
    hub.touch(&touched);
    drop(touched);

    // While startup logs are still loading, nothing is evicted and deadline does not spin.
    assert_eq!(hub.kept_for_test("stale-0"), Some("loading logs"));
    assert_eq!(hub.next_evict_deadline(), None);
    assert_eq!(hub.evict_idle_chats(), 0);

    // Once startup logs finish, next_evict_deadline must schedule stale-0 immediately at `now`
    // (not `now + after`), and back off to `now + after` if tried while held.
    hub.logs_ready.send_replace(true);
    let now = std::time::Duration::from_nanos(hub.clock_now());
    assert_eq!(
        hub.next_evict_deadline(),
        Some(now),
        "untried startup-stale session must schedule immediate eviction at now"
    );
    let held = hub.session_get("stale-0").unwrap();
    assert_eq!(hub.evict_idle_chats(), 0, "held handle keeps stale-0");
    assert_eq!(
        hub.next_evict_deadline(),
        Some(now + after),
        "tried startup-stale session must back off by after instead of spinning"
    );
    // Reset tried mark and verify unheld stale-0 evicts immediately while fresh/touched stay.
    held.evict_tried_at.store(0, Ordering::Relaxed);
    drop(held);
    assert_eq!(hub.next_evict_deadline(), Some(now));
    assert_eq!(hub.kept_for_test("stale-0"), None);
    assert_eq!(hub.kept_for_test("stale-touched"), Some("recently active"));
    assert_eq!(hub.kept_for_test("fresh-0"), Some("recently active"));
    assert_eq!(hub.evict_idle_chats(), 1);
    assert!(!in_map(&hub, "stale-0"));
    assert!(in_map(&hub, "stale-touched"));
    assert!(in_map(&hub, "fresh-0"));
}

#[tokio::test]
async fn startup_stale_non_evictable_session_does_not_spin_reaper_deadline() {
    let hub = Hub::new(Config::default(), Box::new(crate::store::MemoryStore::default()));
    let clock = crate::clock::ManualClock::new();
    hub.set_clock(clock.clone());
    let after = std::time::Duration::from_secs(DEFAULT_EVICT_IDLE_SECS);
    hub.evicted.set_after(Some(after));

    let old_updated =
        crate::store::now_ms().saturating_sub(DEFAULT_EVICT_IDLE_SECS * 1000 + 60_000);
    let mut watched = meta("stale-watched", "stale-watched", old_updated);
    watched.status = SessionStatus::Idle;
    watched.watching = Some(
        serde_json::from_value(json!({
            "family": "claude",
            "file": "/tmp/nonexistent-stale-watch.jsonl",
            "offset": 0
        }))
        .unwrap(),
    );
    hub.store.save(&watched).unwrap();
    hub.install_stored_session(watched, true, false, true);
    hub.warm_list_order_for_test();

    clock.advance(std::time::Duration::from_secs(5));
    let now = std::time::Duration::from_nanos(hub.clock_now());
    assert_eq!(hub.kept_for_test("stale-watched"), Some("watching"));
    assert_eq!(
        hub.next_evict_deadline(),
        Some(now + after),
        "non-evictable startup-stale session must not return now and spin idle-reaper"
    );
}

#[tokio::test]
async fn cold_boot_with_zero_live_children_spawns_idle_reaper_and_evicts_startup_stale_chats() {
    let hub = Hub::new_loading_with_wireguard(
        Config::default(),
        Box::new(crate::store::MemoryStore::default()),
        Mailbox::memory(),
        None,
    );
    let after = std::time::Duration::from_secs(DEFAULT_EVICT_IDLE_SECS);
    hub.evicted.set_after(Some(after));

    let old_updated =
        crate::store::now_ms().saturating_sub(DEFAULT_EVICT_IDLE_SECS * 1000 + 60_000);
    let stale = meta("cold-stale", "cold-stale", old_updated);
    hub.store.save(&stale).unwrap();
    hub.install_stored_session(stale, true, false, true);

    assert!(!hub.idle_reaper.load(Ordering::SeqCst), "cold boot starts with no idle-reaper task");
    hub.load_logs_async().await;
    assert!(
        hub.idle_reaper.load(Ordering::SeqCst),
        "load_logs must spawn idle-reaper on cold boot"
    );

    // Wait briefly for the newly spawned idle-reaper to evict the startup-stale session.
    let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
    while in_map(&hub, "cold-stale") && tokio::time::Instant::now() < deadline {
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert!(
        !in_map(&hub, "cold-stale"),
        "cold-boot idle-reaper must evict startup-stale chat without waiting 600s"
    );
    assert!(hub.evicted.contains("cold-stale"));
    hub.shutdown_all().await;
}
