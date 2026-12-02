use super::*;

fn request(id: &str) -> Request {
    Request {
        id: id.into(),
        title: format!("Held for your trial: {id}"),
        body: "manaflow-ai/cmux#33705".into(),
        kind: "review".into(),
        source: "GitHub".into(),
        url: Some("https://github.com/manaflow-ai/cmux/pull/33705".into()),
        created_at_ms: 1,
    }
}

#[test]
fn each_request_pushes_once_as_an_ask() {
    let mut pushed = Pushed::load(None);
    let first = pushed.pushes(&[request("fi_a")]);
    assert_eq!(first.len(), 1);
    assert_eq!(first[0].event_id, "feed-fi_a");
    assert_eq!(first[0].kind, "question");
    assert_eq!(first[0].agent.as_deref(), Some("GitHub"));
    assert_eq!(first[0].title.as_deref(), Some("Held for your trial: fi_a"));
    assert_eq!(first[0].state.as_deref(), Some("waiting"));
    // The same set again (a re-sent set, a re-watch): nothing.
    assert!(pushed.pushes(&[request("fi_a")]).is_empty());
    // A second request is new; the first is not.
    let next = pushed.pushes(&[request("fi_a"), request("fi_b")]);
    assert_eq!(next.iter().map(|e| e.event_id.as_str()).collect::<Vec<_>>(), ["feed-fi_b"]);
    // Closed, then open again: not new.
    assert!(pushed.pushes(&[]).is_empty());
    assert!(pushed.pushes(&[request("fi_a")]).is_empty());
}

#[test]
fn a_restart_never_pushes_a_request_again() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("needs-you-pushed.json");
    let mut before = Pushed::load(Some(path.clone()));
    assert_eq!(before.pushes(&[request("fi_a")]).len(), 1);
    // The app (and its hostd) start again and send the same open set.
    let mut after = Pushed::load(Some(path));
    assert!(after.pushes(&[request("fi_a")]).is_empty());
    assert_eq!(after.pushes(&[request("fi_a"), request("fi_c")]).len(), 1);
}

#[test]
fn an_open_request_is_never_forgotten() {
    let mut pushed = Pushed::load(None);
    let open = request("fi_open");
    assert_eq!(pushed.pushes(std::slice::from_ref(&open)).len(), 1);
    for n in 0..PUSHED_LIMIT + 10 {
        pushed.pushes(&[open.clone(), request(&format!("fi_{n}"))]);
    }
    assert!(pushed.pushes(&[open]).is_empty());
    assert!(pushed.order.len() <= PUSHED_LIMIT);
}

#[test]
fn sanitize_keeps_only_what_is_safe_to_serve() {
    let mut bad_id = request("fi a/b");
    bad_id.title = "x".into();
    let mut untitled = request("fi_untitled");
    untitled.title = "  ".into();
    let mut plain_link = request("fi_http");
    plain_link.url = Some("javascript:alert(1)".into());
    let items = sanitize(vec![request("fi_a"), request("fi_a"), bad_id, untitled, plain_link]);
    assert_eq!(items.iter().map(|r| r.id.as_str()).collect::<Vec<_>>(), ["fi_a", "fi_http"]);
    assert_eq!(items[1].url, None);
    assert_eq!(sanitize((0..100).map(|n| request(&format!("fi_{n}"))).collect()).len(), MAX_ITEMS);
    // Its push id (`feed-<id>`) must name it whole.
    assert!(sanitize(vec![request(&"a".repeat(60))]).is_empty());
    assert_eq!(push_event(&sanitize(vec![request(&"a".repeat(59))])[0]).event_id.len(), 64);
}

#[tokio::test]
async fn the_set_reaches_subscribers_only_when_it_changes() {
    let mut open = subscribe();
    // Not known until the app sends its first set (an empty list would close every row).
    assert!(open.borrow_and_update().is_none());
    set(vec![request("fi_watch")]);
    assert!(open.has_changed().unwrap());
    let ids = |r: &watch::Receiver<Option<Vec<Request>>>| {
        r.borrow().as_ref().map(|v| v.iter().map(|r| r.id.clone()).collect::<Vec<_>>())
    };
    open.mark_unchanged();
    assert_eq!(ids(&open), Some(vec!["fi_watch".to_owned()]));
    set(vec![request("fi_watch")]);
    assert!(!open.has_changed().unwrap());
    set(Vec::new());
    assert_eq!(ids(&open), Some(Vec::new()));
}
