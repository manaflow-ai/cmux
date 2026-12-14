//! The rows' view of the agent hosts (`host_view.rs`): a row build reads no host record however
//! many hosts run, and the view follows a host that starts, exits, is killed, or was left by the
//! daemon before this one. Work is counted (record reads), never timed.

use super::*;
use crate::config::{Config, StoreMode};
use std::time::Duration;

/// How long a test waits for the view to follow a host's death before it fails. A bound on a
/// wait for an event, not a measure: the death is seen by the watch on the host's lock.
const FOLLOWS: Duration = Duration::from_secs(60);

/// A hub and one idle chat with no agent in this daemon: its row's `resident` is exactly what
/// the view says of its host.
fn hub_with_idle_chat(id: &str) -> (Arc<Hub>, Arc<Session>) {
    let mut config = Config::default();
    config.store.mode = StoreMode::Memory;
    let store = crate::store::open(&config.store, Path::new("/nonexistent")).unwrap();
    let meta: crate::store::SessionMeta = serde_json::from_value(json!({
        "schema": crate::store::META_SCHEMA, "id": id, "name": "lane", "harness": "claude",
        "cwd": "/tmp", "status": "idle", "createdAt": 1, "updatedAt": 1
    }))
    .unwrap();
    store.save(&meta).unwrap();
    let hub = Hub::new(config, store);
    let session = hub.make_session(meta);
    hub.sessions.lock().unwrap().insert(id.to_owned(), session.clone());
    (hub, session)
}

fn resident(hub: &Hub, session: &Session) -> bool {
    hub.session_list_summary(session)["residency"]["resident"] == true
}

/// Says the hosts changed and waits for the read that covers it.
async fn read_again(hub: &Hub, ending: Option<&str>) {
    hub.hosts_changed(ending);
    hub.host_view().settled().await;
}

async fn follows_to_death(hub: &Hub, id: &str) {
    tokio::time::timeout(FOLLOWS, hub.host_view().gone(id))
        .await
        .expect("the view follows the host to its death");
}

/// The counting test: M rows of one chat built beside H live hosts read the host records zero
/// times, for H = 2 and H = 200, and its row still says its host runs.
#[tokio::test]
async fn a_row_build_reads_no_host_record_beside_2_hosts_or_200() {
    const ROWS: u64 = 500;
    for hosts in [2usize, 200] {
        let (hub, session) = hub_with_idle_chat("counted-chat");
        let mut fake = FakeHosts::new();
        fake.start(&session.id);
        for n in 1..hosts {
            fake.start(&format!("other-chat-{n}"));
        }
        hub.read_hosts_in(fake.dir());
        read_again(&hub, None).await;
        assert_eq!(hub.host_view().live().len(), hosts, "the warm-up read found every host");

        let view_before = hub.host_view().loads();
        let thread_before = crate::agent_host::record_loads::here();
        for _ in 0..ROWS {
            // The list row and the full row: what a watcher and an attached client are sent.
            assert!(resident(&hub, &session));
            assert_eq!(hub.session_summary(&session)["residency"]["resident"], true);
        }
        let by_view = hub.host_view().loads() - view_before;
        let on_this_thread = crate::agent_host::record_loads::here() - thread_before;
        eprintln!(
            "HOST-VIEW hosts {hosts} rows {} record loads by the view {by_view} on the row's thread {on_this_thread}",
            2 * ROWS
        );
        assert_eq!(by_view, 0, "{hosts} hosts: the view read the records for a row");
        assert_eq!(on_this_thread, 0, "{hosts} hosts: a row build read the records itself");
    }
}

/// A host that starts is in the view once its start says so, with one read, and not before:
/// nothing reads the records on a timer.
#[tokio::test]
async fn a_host_that_starts_is_seen_when_its_start_says_so() {
    let (hub, session) = hub_with_idle_chat("started-chat");
    let mut fake = FakeHosts::new();
    hub.read_hosts_in(fake.dir());
    read_again(&hub, None).await;
    assert!(!resident(&hub, &session), "no host yet");

    fake.start(&session.id);
    let before = hub.host_view().loads();
    assert!(!resident(&hub, &session), "a row build never reads the records to find it");
    assert_eq!(hub.host_view().loads(), before);
    // `start_hosted`, after the host's record is written.
    read_again(&hub, None).await;
    assert!(resident(&hub, &session), "the host that started is seen");
    assert_eq!(hub.host_view().loads() - before, 1, "one read for one change");
}

/// A host that exits cleanly: its record and lock are gone when the daemon hears of the exit.
#[tokio::test]
async fn a_host_that_exited_cleanly_is_gone_at_the_word_of_its_exit() {
    let (hub, session) = hub_with_idle_chat("exited-chat");
    let mut fake = FakeHosts::new();
    fake.start(&session.id);
    fake.start("another-chat");
    hub.read_hosts_in(fake.dir());
    read_again(&hub, None).await;
    assert!(resident(&hub, &session));

    fake.exit(&session.id);
    // `Inbound::Exited`.
    read_again(&hub, Some(&session.id)).await;
    assert!(!resident(&hub, &session), "an exited host is not shown as running");
    assert!(hub.host_view().live().contains("another-chat"), "the other host still runs");
}

/// The word of an agent's exit reaches the daemon before its host has removed its record and let
/// go of its lock. The read made at that word still finds the host alive; the view then follows
/// it to its death with no further word.
#[tokio::test]
async fn a_host_still_ending_at_the_word_of_its_exit_is_followed_to_its_death() {
    let (hub, session) = hub_with_idle_chat("ending-chat");
    let mut fake = FakeHosts::new();
    fake.start(&session.id);
    hub.read_hosts_in(fake.dir());
    // `Inbound::Exited`, while the host is still up.
    read_again(&hub, Some(&session.id)).await;
    assert!(resident(&hub, &session), "still alive: still shown");

    fake.exit(&session.id);
    follows_to_death(&hub, &session.id).await;
    assert!(!resident(&hub, &session));
}

/// A host that is killed leaves its record behind and says nothing. One whose link this daemon
/// held is read again at the broken link; one it never adopted is followed by its lock.
#[tokio::test]
async fn a_killed_host_is_gone_though_its_record_stays() {
    let (hub, session) = hub_with_idle_chat("killed-chat");
    let mut fake = FakeHosts::new();
    fake.start(&session.id);
    fake.start("unadopted-chat");
    hub.read_hosts_in(fake.dir());
    // The adoption pass ended: neither chat has an agent here, so both hosts are followed.
    hub.hosts_adopted();
    hub.host_view().settled().await;
    assert!(resident(&hub, &session));
    assert!(hub.host_view().live().contains("unadopted-chat"));

    // Killed, and the daemon hears its link break (`Inbound::LinkBroken`).
    fake.kill(&session.id);
    read_again(&hub, Some(&session.id)).await;
    assert!(!resident(&hub, &session), "a dead host is not shown as running");
    assert!(
        crate::agent_host::record_path(fake.dir(), &session.id).exists(),
        "its record is still there: the lock, not the record, is the proof"
    );

    // Killed with no word to this daemon at all.
    fake.kill("unadopted-chat");
    follows_to_death(&hub, "unadopted-chat").await;
}

/// A daemon that takes over after a restart: it finds the hosts the last one left (one alive, one
/// that died while no daemon ran), follows the one it does not adopt, and its rows read no record.
#[tokio::test]
async fn a_daemon_that_takes_over_finds_the_hosts_left_and_follows_them() {
    let mut fake = FakeHosts::new();
    fake.start("kept-chat");
    fake.start("died-meanwhile");
    fake.start("left-chat");
    fake.kill("died-meanwhile");

    // The next daemon: a new hub and a new view over the same folder.
    let (hub, session) = hub_with_idle_chat("kept-chat");
    hub.read_hosts_in(fake.dir());
    hub.hosts_adopted();
    hub.host_view().settled().await;
    let live = hub.host_view().live();
    assert!(live.contains("kept-chat") && live.contains("left-chat"), "{live:?}");
    assert!(!live.contains("died-meanwhile"), "a host that died meanwhile is not live");

    let before = hub.host_view().loads();
    for _ in 0..100 {
        assert!(resident(&hub, &session));
    }
    assert_eq!(hub.host_view().loads(), before, "its rows read no record");

    fake.exit("left-chat");
    follows_to_death(&hub, "left-chat").await;
    assert!(resident(&hub, &session), "the host that still runs is still shown");
}

/// Records that cannot be read prove no host gone: the last set is kept.
#[tokio::test]
async fn a_read_that_fails_keeps_the_last_set() {
    let (hub, session) = hub_with_idle_chat("kept-on-failure");
    let mut fake = FakeHosts::new();
    fake.start(&session.id);
    hub.read_hosts_in(fake.dir());
    read_again(&hub, None).await;
    assert!(resident(&hub, &session));

    hub.host_view().set_reader(Arc::new(|| None));
    let before = hub.host_view().loads();
    read_again(&hub, Some(&session.id)).await;
    assert_eq!(hub.host_view().loads() - before, 1, "the read was tried");
    assert!(resident(&hub, &session), "a failed read proves no host gone");
}

/// Many changes said at once share reads: the records are not read once per word.
#[tokio::test]
async fn changes_said_together_share_a_read() {
    let (hub, _session) = hub_with_idle_chat("burst-chat");
    let fake = FakeHosts::new();
    hub.read_hosts_in(fake.dir());
    read_again(&hub, None).await;
    let before = hub.host_view().loads();
    for _ in 0..1_000 {
        hub.hosts_changed(None);
    }
    hub.host_view().settled().await;
    let reads = hub.host_view().loads() - before;
    eprintln!("HOST-VIEW changes 1000 reads {reads}");
    // Said on one thread with no await between them: the reading task runs only after the last.
    assert!(reads <= 2, "{reads} reads for 1,000 changes said together");
}

/// A hub with no runtime (a plain thread) reads the records where the change is said.
#[test]
fn a_change_said_with_no_runtime_is_read_at_once() {
    let (hub, session) = hub_with_idle_chat("no-runtime-chat");
    let mut fake = FakeHosts::new();
    hub.read_hosts_in(fake.dir());
    fake.start(&session.id);
    hub.hosts_changed(None);
    assert!(resident(&hub, &session));
    fake.exit(&session.id);
    hub.hosts_changed(Some(&session.id));
    assert!(!resident(&hub, &session));
}
