use super::*;

fn control(value: Value) -> Vec<u8> {
    serde_json::to_vec(&value).unwrap()
}

fn rb(body: Value) -> Vec<u8> {
    control(serde_json::json!({"t": "service", "service": "rb/1", "body": body}))
}

#[test]
fn viewer_messages_pass_and_host_ones_do_not() {
    assert_eq!(filter_frame(STREAM_DATAGRAM, &[0x10, 4]), FrameVerdict::Forward);
    for body in [
        serde_json::json!({"t": "rb.screen", "seq": 1, "screen": {}}),
        serde_json::json!({"t": "rb.history", "op": "back"}),
    ] {
        assert_eq!(filter_frame(STREAM_CONTROL, &rb(body)), FrameVerdict::Forward);
    }
    // Every rb.navigate waits for the address check (browser_policy), whatever its scheme.
    for url in ["https://example.com/a", "about:blank", "file:///etc/passwd", "javascript:alert(1)"] {
        assert_eq!(
            filter_frame(STREAM_CONTROL, &rb(serde_json::json!({"t": "rb.navigate", "url": url}))),
            FrameVerdict::Navigate(url.into())
        );
    }
    assert_eq!(
        filter_frame(STREAM_CONTROL, &control(serde_json::json!({"t": "stop"}))),
        FrameVerdict::Forward
    );
    for (frame, kind) in [
        (rb(serde_json::json!({"t": "rb.navigate"})), STREAM_CONTROL),
        (rb(serde_json::json!({"t": "rb.page", "url": "x"})), STREAM_CONTROL),
        (rb(serde_json::json!({"t": "rb.clipboard.push", "seq": 1, "items": []})), STREAM_CONTROL),
        (
            control(serde_json::json!({"t": "service", "service": "desktop", "body": {"t": "rb.open"}})),
            STREAM_CONTROL,
        ),
        (control(serde_json::json!({"t": "hello", "token": "00"})), STREAM_CONTROL),
        (control(serde_json::json!({"t": "start", "key": "k", "mode": "m"})), STREAM_CONTROL),
        (b"not json".to_vec(), STREAM_CONTROL),
        (vec![0; 16], cmux_rd_proto::STREAM_BULK),
    ] {
        assert!(
            matches!(filter_frame(kind, &frame), FrameVerdict::Drop(_)),
            "{}",
            String::from_utf8_lossy(&frame)
        );
    }
}

#[tokio::test]
async fn the_broker_asks_the_app_and_tells_it_to_stop() {
    let events = Arc::new(std::sync::Mutex::new(Vec::new()));
    let seen = Arc::clone(&events);
    let broker = Arc::new(BrowserBroker::new(Arc::new(move |event: &crate::control::Event| {
        seen.lock().unwrap().push(serde_json::to_value(event).unwrap());
    })));
    let launch = broker.launcher();
    let pending = tokio::spawn(launch(LaunchRequest { tab: "s4".into(), url: "https://example.com".into() }));
    while events.lock().unwrap().is_empty() {
        tokio::task::yield_now().await;
    }
    let asked = events.lock().unwrap()[0].clone();
    assert_eq!(asked["type"], "need_browser");
    assert_eq!(asked["tab"], "s4");
    let request = asked["request"].as_u64().unwrap();
    broker.answer(request, Ok(("127.0.0.1:4100".into(), "secret".into())));
    let mut host = pending.await.unwrap().unwrap();
    assert_eq!(host.addr.port(), 4100);
    assert!(host.guard.alive());
    broker.gone("s4");
    assert!(!host.guard.alive());
    drop(host);
    // Already gone: no stop request.
    assert_eq!(events.lock().unwrap().len(), 1);

    let pending = tokio::spawn(launch(LaunchRequest { tab: "s5".into(), url: "about:blank".into() }));
    while events.lock().unwrap().len() < 2 {
        tokio::task::yield_now().await;
    }
    let request = events.lock().unwrap()[1]["request"].as_u64().unwrap();
    broker.answer(request, Ok(("10.0.0.1:4100".into(), "secret".into())));
    assert!(pending.await.unwrap().is_err(), "a non-loopback host is refused");

    let pending = tokio::spawn(launch(LaunchRequest { tab: "s6".into(), url: "about:blank".into() }));
    while events.lock().unwrap().len() < 3 {
        tokio::task::yield_now().await;
    }
    let request = events.lock().unwrap()[2]["request"].as_u64().unwrap();
    broker.answer(request, Ok(("127.0.0.1:4101".into(), "secret".into())));
    drop(pending.await.unwrap().unwrap());
    let stop = events.lock().unwrap()[3].clone();
    assert_eq!(stop, serde_json::json!({"type": "browser_stop", "tab": "s6"}));
}

struct Alive;
impl HostGuard for Alive {
    fn alive(&mut self) -> bool {
        true
    }
}

fn fake_launcher() -> Launcher {
    Arc::new(|_request: LaunchRequest| {
        Box::pin(async {
            Ok(RunningHost {
                addr: "127.0.0.1:9".parse().unwrap(),
                secret: "s".into(),
                guard: Box::new(Alive),
            })
        })
    })
}

/// transport-verify-20261019.md defect 7: the host limit stopped the
/// shown tab's page. A host the phone shows is stopped last, and its
/// viewer hears `evicted` (the page reopens), not `replaced`.
#[tokio::test]
async fn the_host_limit_stops_a_hidden_tab_before_the_shown_one() {
    let config = BrowserConfig::new(Some(fake_launcher()), 2);
    let shown = config.claim("s1", "about:blank").await.unwrap();
    let mut hidden = config.claim("s2", "about:blank").await.unwrap();
    // s2 opened last (it was used more recently), but the phone hides it.
    hidden.visible.store(false, std::sync::atomic::Ordering::SeqCst);
    let _third = config.claim("s3", "about:blank").await.unwrap();
    assert_eq!(config.running_tabs().await, vec!["s1".to_owned(), "s3".to_owned()]);
    assert_eq!(hidden.stopped.try_recv(), Ok(Stop::Evicted));
    drop(shown);
}

/// cmux issue 31488: a Cloud desktop's host stops when its viewer leaves, so the Mac's VNC
/// session to the machine closes; a newer viewer's host stays.
#[tokio::test]
async fn release_and_stop_ends_the_host_only_for_its_own_viewer() {
    let config = BrowserConfig::new(Some(fake_launcher()), 2);
    let first = config.claim("c~vm~team", "").await.unwrap();
    let second = config.claim("c~vm~team", "").await.unwrap();
    config.release_and_stop("c~vm~team", first.viewer).await;
    assert_eq!(config.running_tabs().await, vec!["c~vm~team".to_owned()]);
    config.release_and_stop("c~vm~team", second.viewer).await;
    assert!(config.running_tabs().await.is_empty());
}

#[tokio::test]
async fn a_second_viewer_of_a_tab_replaces_the_first() {
    let config = BrowserConfig::new(Some(fake_launcher()), 2);
    let mut first = config.claim("s1", "about:blank").await.unwrap();
    let _second = config.claim("s1", "about:blank").await.unwrap();
    assert_eq!(first.stopped.try_recv(), Ok(Stop::Replaced));
}

#[test]
fn the_phone_says_which_tab_is_shown() {
    assert_eq!(visibility(&rb(serde_json::json!({"t": "rb.visibility", "visible": true}))), Some(true));
    assert_eq!(visibility(&rb(serde_json::json!({"t": "rb.visibility", "visible": false}))), Some(false));
    assert_eq!(visibility(&rb(serde_json::json!({"t": "rb.screen", "visible": true}))), None);
    assert_eq!(visibility(b"not json"), None);
}

#[test]
fn tabs_and_urls() {
    assert!(valid_tab("s12"));
    assert!(valid_tab("t-abc_1.x"));
    assert!(!valid_tab("../x"));
    assert!(!valid_tab(".x"));
    assert!(!valid_tab(""));
    assert!(!valid_tab("a/b"));
}

struct NoMac(std::sync::atomic::AtomicUsize);
impl crate::browser_policy::MacPages for NoMac {
    fn view(&self) -> BoxFuture<'_, crate::browser_policy::MacView> {
        self.0.fetch_add(1, Ordering::SeqCst);
        Box::pin(async { crate::browser_policy::MacView::default() })
    }
}

fn rb_body(frame: &[u8]) -> Value {
    let mut deframer = StreamDeframer::default();
    deframer.extend(frame);
    let (kind, payload) = deframer.next_frame().unwrap().unwrap();
    assert_eq!(kind, STREAM_CONTROL);
    let control: Value = serde_json::from_slice(&payload).unwrap();
    assert_eq!(control["service"], "rb/1");
    control["body"].clone()
}

#[tokio::test]
async fn a_page_the_phone_may_not_load_is_taken_back() {
    let mac = NoMac(Default::default());
    let mut guard = PageGuard::new(&mac, Some("file:///Users/me/opened-by-mac.html".into()));
    // The page the Mac opened, then the web: shown.
    assert!(matches!(guard.page("file:///Users/me/opened-by-mac.html", false).await, PageVerdict::Forward));
    assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
    // A link out to a file that is not shared: swallowed, the phone told, the host sent back.
    let PageVerdict::TakeBack { to_phone, to_host } =
        guard.page("file:///Users/me/.ssh/id_ed25519", true).await
    else {
        panic!("not taken back")
    };
    let notice = rb_body(&to_phone);
    assert_eq!(notice["t"], "rb.navigate.refused");
    assert_eq!(notice["url"], "file:///Users/me/.ssh/id_ed25519");
    assert_eq!(notice["reason"], "This file isn't in a folder this Mac shares with your iPhone.");
    assert_eq!(notice["code"], "file_not_shared");
    assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.history", "op": "back"}));
    // Its later facts (title, loading) are swallowed too, then the page it went back to shows.
    assert!(matches!(guard.page("file:///Users/me/.ssh/id_ed25519", true).await, PageVerdict::Swallow));
    assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
    // The same link followed again is taken back again, not swallowed.
    assert!(matches!(
        guard.page("file:///Users/me/.ssh/id_ed25519", true).await,
        PageVerdict::TakeBack { .. }
    ));
    assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
    // With no history (the page replaced itself), the host goes to the last shown page.
    let PageVerdict::TakeBack { to_host, .. } = guard.page("chrome://settings", false).await else {
        panic!("not taken back")
    };
    assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.navigate", "url": "https://example.com/"}));
    // A page that keeps bouncing back to the shown page: the fourth take-back in a
    // row stops on the blank page.
    assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
    let PageVerdict::TakeBack { to_host, .. } = guard.page("chrome://settings", true).await else {
        panic!("not taken back")
    };
    assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.navigate", "url": "about:blank"}));
    // A redirecting page (a new allowed page that did not stay) does not reset it.
    assert!(matches!(guard.page("https://redirect.example/", true).await, PageVerdict::Forward));
    let PageVerdict::TakeBack { to_host, .. } = guard.page("chrome://flags", true).await else {
        panic!("not taken back")
    };
    assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.navigate", "url": "about:blank"}));
    // Browsing on from a page that stayed starts the count again.
    guard.shown_at = guard.shown_at.map(|at| at - SETTLED);
    assert!(matches!(guard.page("https://example.org/", true).await, PageVerdict::Forward));
    let PageVerdict::TakeBack { to_host, .. } = guard.page("chrome://flags", true).await else {
        panic!("not taken back")
    };
    assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.history", "op": "back"}));
    // Web pages never ask the Mac.
    let before = mac.0.load(Ordering::SeqCst);
    assert!(guard.navigate("https://cmux.com/").await.is_ok());
    assert_eq!(mac.0.load(Ordering::SeqCst), before);
}

#[tokio::test]
async fn refused_links_on_a_page_that_stays_never_blank_it() {
    let mac = NoMac(Default::default());
    let mut guard = PageGuard::new(&mac, None);
    assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
    for i in 0..(MAX_TAKE_BACKS + 3) {
        // The person reads the page a while, then taps a refused link.
        guard.shown_at = guard.shown_at.map(|at| at - SETTLED);
        let PageVerdict::TakeBack { to_host, .. } = guard.page(&format!("chrome://link-{i}"), true).await
        else {
            panic!("not taken back")
        };
        assert_eq!(rb_body(&to_host), serde_json::json!({"t": "rb.history", "op": "back"}), "link {i}");
        assert!(matches!(guard.page("https://example.com/", true).await, PageVerdict::Forward));
    }
}

#[test]
fn the_hosts_file_policy_names_the_shared_folders_and_the_macs_pages() {
    let base = tempfile::tempdir().unwrap();
    let home = std::fs::canonicalize(base.path()).unwrap().join("home");
    let shared = home.join("work");
    let downloads = home.join("Downloads");
    for dir in [&shared, &downloads] {
        std::fs::create_dir_all(dir).unwrap();
    }
    std::fs::write(downloads.join("mac page.html"), "x").unwrap();
    let view = crate::browser_policy::MacView { roots: vec![shared.clone()], browser_urls: vec![] };
    let approved = vec![
        crate::browser_policy::file_url(&downloads.join("mac page.html")),
        "chrome://version/".to_owned(),
    ];
    let body = file_policy(&view, &approved);
    assert_eq!(body["t"], "rb.file_policy");
    // The Mac's page is one file; its folder (Downloads) is never a root.
    assert_eq!(body["roots"], serde_json::json!([shared]));
    assert_eq!(body["files"], serde_json::json!([downloads.join("mac page.html")]));
}

#[tokio::test]
async fn the_policy_is_sent_once_and_again_when_it_changes() {
    let mac = NoMac(Default::default());
    let mut guard = PageGuard::new(&mac, None);
    guard.refresh_view().await;
    let first = guard.policy_update().expect("first policy");
    assert_eq!(rb_body(&first)["t"], "rb.file_policy");
    assert!(guard.policy_update().is_none());
    guard.approve("file:///");
    assert!(guard.policy_update().is_some());
}

#[tokio::test]
async fn checks_share_one_read_of_the_mac_per_burst() {
    let mac = NoMac(Default::default());
    let mut guard = PageGuard::new(&mac, None);
    assert!(guard.navigate("chrome://a").await.is_err());
    assert!(guard.navigate("file:///b").await.is_err());
    assert_eq!(mac.0.load(Ordering::SeqCst), 1);
    // An old read is read again.
    if let Some((at, _)) = guard.view.as_mut() {
        *at -= VIEW_TTL;
    }
    assert!(guard.navigate("chrome://c").await.is_err());
    assert_eq!(mac.0.load(Ordering::SeqCst), 2);
}

#[tokio::test]
async fn the_open_address_stays_approved() {
    let mac = NoMac(Default::default());
    let opened = "file:///Users/me/opened-by-mac.html";
    let mut guard = PageGuard::new(&mac, Some(opened.into()));
    for i in 0..(MAX_APPROVED + 5) {
        guard.approve(&format!("chrome://page-{i}"));
    }
    assert_eq!(guard.approved.len(), MAX_APPROVED);
    assert_eq!(guard.approved[0], opened);
    assert!(guard.navigate(opened).await.is_ok());
    // A shared file is not remembered: with no folder shared it no longer loads.
    assert!(guard.navigate("file:///Users/me/was-shared.html").await.is_err());
}

#[test]
fn host_pages_are_read() {
    let page = rb(serde_json::json!({"t": "rb.page", "url": "https://a.b/", "title": "", "loading": false,
                                      "can_go_back": true, "can_go_forward": false}));
    assert_eq!(page_url(&page), Some(("https://a.b/".into(), true)));
    assert_eq!(page_url(&rb(serde_json::json!({"t": "rb.title", "url": "x"}))), None);
    assert_eq!(page_url(b"nope"), None);
}

#[test]
fn hello_carries_the_secret_and_the_rb_service() {
    let frame = hello_frame(
        "ab".repeat(32).as_str(),
        &Peer {
            device_id: "phone".into(),
            session_id: "s".into(),
            video: None,
            session_exposure: None,
            route: None,
            path: None,
            viewport: None,
        },
    );
    let mut deframer = StreamDeframer::default();
    deframer.extend(&frame);
    let (kind, payload) = deframer.next_frame().unwrap().unwrap();
    assert_eq!(kind, STREAM_CONTROL);
    let value: Value = serde_json::from_slice(&payload).unwrap();
    assert_eq!(value["t"], "hello");
    assert_eq!(value["service"], "rb/1");
    assert_eq!(value["token"], "ab".repeat(32));
    assert_eq!(value["caps"][0], INPUT_SERVICE);
}
