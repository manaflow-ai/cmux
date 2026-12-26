//! `send_check.rs`: what one read of the hub's address book says about a send's name.

use super::*;
use crate::mesh::{BookDaemon, RoleClaim};

fn row(host: &str, name: &str, former: &[&str], roles: &[(&str, u64)]) -> BookSession {
    BookSession {
        name: name.into(),
        session_id: format!("id-{name}"),
        host: host.into(),
        former_names: former.iter().map(|n| (*n).to_owned()).collect(),
        roles: roles
            .iter()
            .map(|(a, at)| RoleClaim { address: (*a).into(), claimed_at: *at })
            .collect(),
        ..BookSession::default()
    }
}

fn book(daemons: &[&str], sessions: Vec<BookSession>) -> AddressBook {
    AddressBook {
        asleep: None,
        daemons: daemons
            .iter()
            .map(|h| BookDaemon { host: (*h).into(), ..BookDaemon::default() })
            .collect(),
        sessions,
    }
}

#[test]
fn a_bare_peer_session_id_is_qualified_with_its_host() {
    let b = book(&["far"], vec![row("far", "lane", &[], &[])]);
    assert_eq!(qualified(&b, "id-lane"), Some("far/id-lane".into()));
    assert_eq!(qualified(&b, "id-other"), None);
    // Two hosts listing one id is not a single session: left as it was.
    let b = book(&["a", "b"], vec![row("a", "lane", &[], &[]), row("b", "lane", &[], &[])]);
    assert_eq!(qualified(&b, "id-lane"), None);
}

#[test]
fn a_bare_id_on_no_host_is_refused_at_once_and_a_bare_name_is_left_alone() {
    let id = "01a215f7-98cd-76b1-8baf-fa47cb047481";
    let mut lane = row("far", "lane", &[], &[]);
    lane.session_id = id.into();
    let b = book(&["far"], vec![lane]);
    assert_eq!(bare_id(&b, id), Check::Successor(format!("far/{id}")));
    let empty = book(&["far"], vec![row("far", "other", &[], &[])]);
    let Check::Refuse(text) = bare_id(&empty, id) else { panic!("not refused") };
    assert!(text.contains("HOST/ID"), "{text}");
    // Not an id's shape: a role or a peer's short name this check cannot see is never refused.
    assert_eq!(bare_id(&empty, "lane"), Check::Queue(None));
}

#[test]
fn a_live_session_on_the_book_is_queued_checked() {
    let b = book(&["far"], vec![row("far", "lane", &[], &[])]);
    assert_eq!(in_book(&b, "far/lane"), Check::Queue(None));
}

#[test]
fn a_successor_takes_a_dead_name_by_host_name_or_bare_name_on_its_host() {
    let b = book(&["near"], vec![row("near", "lane-2", &["far/lane"], &[])]);
    assert_eq!(in_book(&b, "far/lane"), Check::Successor("near/lane-2".into()));
    let b = book(&["far"], vec![row("far", "lane-2", &["lane"], &[])]);
    assert_eq!(in_book(&b, "far/lane"), Check::Successor("far/lane-2".into()));
    // A bare former name on another host is not this one.
    let b = book(&["near"], vec![row("near", "lane-2", &["lane"], &[])]);
    assert!(matches!(in_book(&b, "far/lane"), Check::Queue(Some(_))));
}

#[test]
fn several_successors_are_refused_with_their_names() {
    let b = book(
        &["a", "b"],
        vec![row("a", "x", &["far/lane"], &[]), row("b", "y", &["far/lane"], &[])],
    );
    let Check::Refuse(text) = in_book(&b, "far/lane") else { panic!("not refused") };
    assert!(text.contains("a/x") && text.contains("b/y"), "{text}");
}

#[test]
fn a_live_host_without_the_name_is_no_session_and_a_down_one_is_unchecked() {
    let b = book(&["far"], vec![row("far", "other", &[], &[])]);
    assert!(matches!(in_book(&b, "far/gone"), Check::Refuse(_)));
    let b = book(&[], vec![]);
    let Check::Queue(Some(why)) = in_book(&b, "far/gone") else { panic!("not unchecked") };
    assert!(why.starts_with("not checked"), "{why}");
}

#[test]
fn a_role_goes_to_its_latest_claim() {
    let b = book(
        &["a", "b"],
        vec![row("a", "old", &[], &[("goal:ci", 1)]), row("b", "new", &[], &[("goal:ci", 2)])],
    );
    assert_eq!(in_book(&b, "goal:ci"), Check::Successor("b/new".into()));
    assert!(matches!(in_book(&b, "goal:nobody"), Check::Refuse(_)));
}

#[test]
fn an_agent_link_names_the_one_session_with_its_id_or_harness_id() {
    let link = |session: &str, host: Option<&str>| crate::agent_link::AgentLink {
        harness: "claude".into(),
        session: session.into(),
        host: host.map(str::to_owned),
        ..Default::default()
    };
    let mut a = row("far", "lane", &[], &[]);
    a.agent_session_id = Some("agent-1".into());
    let b = book(&["far"], vec![a.clone()]);
    assert_eq!(by_link(&b, &link("id-lane", None)), Ok("far/id-lane".into()));
    assert_eq!(by_link(&b, &link("agent-1", None)), Ok("far/id-lane".into()));
    assert!(by_link(&b, &link("agent-1", Some("near"))).unwrap_err().starts_with("no session"));
    assert!(by_link(&b, &link("nobody", None)).unwrap_err().starts_with("no session: nobody"));
    let mut c = a.clone();
    c.host = "near".into();
    let two = book(&["far", "near"], vec![a, c]);
    assert!(by_link(&two, &link("agent-1", None)).unwrap_err().starts_with("no single session"));
}

/// A hub that holds every read of its book (the duress bench's `hubslow`), counting the reads.
struct HeldBook(std::sync::atomic::AtomicUsize);

impl MeshHub for HeldBook {
    fn inbox(
        &self,
        _: Duration,
        _: usize,
    ) -> futures::future::BoxFuture<'_, Result<Vec<crate::mesh::InMessage>, crate::mesh::HubError>>
    {
        Box::pin(std::future::pending())
    }
    fn ack<'a>(
        &'a self,
        _: &'a str,
        _: &'a crate::mesh::Ack,
    ) -> futures::future::BoxFuture<'a, Result<(), crate::mesh::HubError>> {
        Box::pin(std::future::pending())
    }
    fn heartbeat<'a>(
        &'a self,
        _: &'a crate::mesh::Heartbeat,
    ) -> futures::future::BoxFuture<'a, Result<crate::mesh::HeartbeatReply, crate::mesh::HubError>>
    {
        Box::pin(std::future::pending())
    }
    fn send<'a>(
        &'a self,
        _: &'a crate::mesh::OutMessage,
    ) -> futures::future::BoxFuture<'a, Result<crate::mesh::Receipt, crate::mesh::HubError>> {
        Box::pin(std::future::pending())
    }
    fn receipt<'a>(
        &'a self,
        _: &'a str,
    ) -> futures::future::BoxFuture<'a, Result<crate::mesh::Receipt, crate::mesh::HubError>> {
        Box::pin(std::future::pending())
    }
    fn sessions(
        &self,
    ) -> futures::future::BoxFuture<'_, Result<AddressBook, crate::mesh::HubError>> {
        self.0.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Box::pin(std::future::pending())
    }
}

/// A send's name check waits at most `BOOK_WAIT` for a held book, and the sends after it skip
/// the book for `BOOK_QUIET` (queued unchecked at once). Before, each one waited 3 s: hubslow
/// CLI `send --no-wait` p99 3317 ms.
#[tokio::test(start_paused = true)]
async fn a_held_book_costs_one_send_its_short_wait_and_the_next_ones_nothing() {
    let mut config = crate::config::Config::default();
    config.store.mode = crate::config::StoreMode::Memory;
    let store = crate::store::open(&config.store, std::path::Path::new("/nonexistent")).unwrap();
    let hub = Hub::new(config, store);
    let held = Arc::new(HeldBook(Default::default()));
    let mesh: Arc<dyn MeshHub> = held.clone();
    let reads = || held.0.load(std::sync::atomic::Ordering::SeqCst);

    let start = tokio::time::Instant::now();
    let Check::Queue(Some(why)) = check(&hub, &mesh, "far/lane").await else { panic!() };
    assert_eq!(start.elapsed(), BOOK_WAIT, "{why}");
    assert!(BOOK_WAIT <= Duration::from_millis(300));
    assert_eq!(reads(), 1);

    let start = tokio::time::Instant::now();
    let Check::Queue(Some(why)) = check(&hub, &mesh, "far/lane").await else { panic!() };
    assert_eq!(start.elapsed(), Duration::ZERO, "{why}");
    assert_eq!(reads(), 1, "the quiet stretch skips the book");

    tokio::time::sleep(BOOK_QUIET).await;
    assert!(read_book(&hub, &mesh).await.is_err());
    assert_eq!(reads(), 2, "after the quiet stretch the book is read again");
}

/// lane-b, 2026-11-29: two sends to `cmux-hosted-full-base-red`, a name no session ever had (its
/// `new` answered `starting` with no id), were kept when the hub did not answer the inline post
/// in time, exit 0, and each failed 9 minutes later. A bare name the book lists nowhere, with no
/// start of it running here, is no session in the call; one a start is bringing waits for it.
#[test]
fn a_send_to_a_name_never_listed_fails_when_called() {
    let name = "cmux-hosted-full-base-red";
    let b = book(&["lane-b", "lane-c"], vec![row("lane-b", "glaeda", &[], &[])]);
    let Check::Refuse(text) = bare_name(&b, name, false) else { panic!("not refused") };
    assert!(text.contains("no start of it is running"), "{text}");
    let Check::Queue(Some(why)) = bare_name(&b, name, true) else { panic!("not kept") };
    assert!(why.contains("being started"), "{why}");
    // Listed by its name, a former name or its handle: kept, as before.
    assert_eq!(bare_name(&b, "glaeda", false), Check::Queue(None));
    let b = book(&["lane-b"], vec![row("lane-b", "glaeda-2", &[name], &[])]);
    assert_eq!(bare_name(&b, name, false), Check::Successor("lane-b/glaeda-2".into()));
    let mut handled = row("lane-b", "x", &[], &[]);
    handled.handle = Some("Mango".into());
    assert_eq!(bare_name(&book(&["lane-b"], vec![handled]), "Mango", false), Check::Queue(None));
    // An id's shape the book lists nowhere is still `bare_id`'s refusal.
    let id = "01a215f7-98cd-76b1-8baf-fa47cb047481";
    assert!(matches!(bare_name(&b, id, false), Check::Refuse(_)));
}
