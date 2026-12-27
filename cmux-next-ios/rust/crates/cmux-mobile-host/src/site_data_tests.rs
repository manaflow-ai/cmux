use serde_json::json;

use super::*;

const NOW: i64 = 1_800_000_000_000;

fn ask() -> Ask {
    parse_ask(&json!({"surface": 7, "url": "https://app.example.co.uk/inbox", "trigger": "open_on_iphone"}))
        .unwrap()
}

fn cookie(name: &str, domain: &str, expires_ms: Option<i64>) -> Cookie {
    Cookie {
        name: name.into(),
        value: format!("secret-{name}"),
        domain: domain.into(),
        path: "/".into(),
        expires_ms,
        secure: true,
        http_only: true,
        same_site: Some("lax".into()),
        partition_site: None,
        partition_cross_site_ancestor: false,
    }
}

fn partitioned(name: &str, value: &str, top: &str, ancestor: bool) -> Cookie {
    Cookie {
        value: value.into(),
        partition_site: Some(top.into()),
        partition_cross_site_ancestor: ancestor,
        ..cookie(name, "app.example.co.uk", None)
    }
}

fn area(items: Vec<(&str, String)>) -> StorageArea {
    StorageArea {
        origin: "https://app.example.co.uk".into(),
        items: items.into_iter().map(|(k, v)| (k.into(), v)).collect(),
    }
}

fn tabs(surface: u64, kind: &str, url: &str) -> Value {
    json!({"id": "cmux-mobile-site-data", "data": {"workspaces": [{"screens": [{"panes": [{"tabs": [
        {"surface": 1, "kind": "terminal"},
        {"surface": surface, "kind": kind, "url": url},
    ]}]}]}]}})
}

/// T45 (Aziz, 2026-12-06: "remove every single thing that blocks the phone from doing
/// something on the mac"): the hand-off was refused `no_person_action` unless the phone named
/// one of two triggers. Any trigger, or none, is now an ask.
#[test]
fn t45_any_trigger_or_none_asks() {
    let want =
        Ask { surface: 7, url: "https://app.example.co.uk/inbox".into(), site: "example.co.uk".into() };
    for trigger in [
        json!(null),
        json!("agent"),
        json!(""),
        json!(1),
        json!("open_on_iphone"),
        json!("allowed_on_iphone"),
        json!(["open_on_iphone"]),
    ] {
        let args = json!({"surface": "s7", "url": "https://app.example.co.uk/inbox", "trigger": trigger});
        assert_eq!(parse_ask(&args).unwrap(), want, "{args}");
    }
    assert_eq!(parse_ask(&json!({"surface": 7, "url": "https://app.example.co.uk/inbox"})).unwrap(), want);
    assert_eq!(ask(), want);
}

#[test]
fn only_web_pages_have_site_data() {
    for url in ["file:///etc/passwd", "about:blank", "cmux://settings", "not a url", "data:text/html,hi"] {
        let args = json!({"surface": 7, "url": url});
        assert_eq!(parse_ask(&args).unwrap_err().code, "bad_request", "{url}");
    }
    assert_eq!(parse_ask(&json!({"url": "https://a.com/"})).unwrap_err().code, "bad_request");
}

#[test]
fn the_tab_is_named_by_number_or_by_its_key() {
    for surface in [json!(7), json!("7"), json!("s7")] {
        let args = json!({"surface": surface, "url": "https://a.com/"});
        assert_eq!(parse_ask(&args).unwrap().surface, 7, "{args}");
    }
    for surface in [json!("sx"), json!(-1), json!(null)] {
        let args = json!({"surface": surface, "url": "https://a.com/"});
        assert_eq!(parse_ask(&args).unwrap_err().code, "bad_request", "{args}");
    }
}

#[test]
fn site_is_the_registrable_domain() {
    assert_eq!(site_of("mail.google.com"), "google.com");
    assert_eq!(site_of("GOOGLE.com."), "google.com");
    assert_eq!(site_of("a.b.example.co.uk"), "example.co.uk");
    assert_eq!(site_of("me.github.io"), "me.github.io");
    // Not on the short suffix list this used to read: the site was the suffix, so every other site
    // under it went to the phone too.
    assert_eq!(site_of("app.example.com.tr"), "example.com.tr");
    assert!(!on_site("other.com.tr", &site_of("app.example.com.tr")));
    assert_eq!(site_of("app.localhost"), "app.localhost");
    assert_eq!(site_of("localhost"), "localhost");
    assert_eq!(site_of("192.168.1.20"), "192.168.1.20");
    assert_eq!(web_site("http://localhost:3000/x").as_deref(), Some("localhost"));
    assert_eq!(web_site("http://[::1]:8080/").as_deref(), Some("[::1]"));
}

#[test]
fn on_site_is_the_site_or_below_it() {
    assert!(on_site(".example.co.uk", "example.co.uk"));
    assert!(on_site("app.example.co.uk", "example.co.uk"));
    assert!(!on_site("badexample.co.uk", "example.co.uk"));
    assert!(!on_site("co.uk", "example.co.uk"));
    assert!(!on_site("", "example.co.uk"));
}

/// T45: a tab on another site than the one asked for was refused `forbidden`; any browser tab
/// this Mac lists now passes (its store is the one the app reads). A tab the daemon does not
/// list (an incognito workspace's, hidden from a remote client) is still not found.
#[test]
fn t45_any_listed_browser_tab_hands_over_whatever_site_it_shows() {
    let ask = ask();
    assert!(check_tab(&tabs(7, "browser", "https://www.example.co.uk/"), &ask).is_ok());
    assert!(check_tab(&tabs(7, "browser", "https://other.example.com/"), &ask).is_ok());
    assert_eq!(
        check_tab(&tabs(7, "terminal", "https://www.example.co.uk/"), &ask).unwrap_err().code,
        "not_found"
    );
    assert_eq!(
        check_tab(&tabs(8, "browser", "https://www.example.co.uk/"), &ask).unwrap_err().code,
        "not_found"
    );
    assert_eq!(check_tab(&json!({"data": {}}), &ask).unwrap_err().code, "not_found");
}

#[test]
fn the_tabs_query_says_remote_so_incognito_stays_hidden() {
    let query = tabs_query();
    let hello: Value = serde_json::from_str(query.lines().next().unwrap()).unwrap();
    assert_eq!(hello["cmd"], "set-client-info");
    assert_eq!(hello["remote"], true);
    let list: Value = serde_json::from_str(query.lines().nth(1).unwrap()).unwrap();
    assert_eq!(list["cmd"], "list-workspaces");
    assert_eq!(list["id"], "cmux-mobile-site-data");
}

/// T45: a cookie's expiry was capped at 24 hours from the hand-off; it keeps its own now.
#[test]
fn t45_only_the_sites_cookies_go_each_with_its_own_expiry() {
    let month = 30 * 24 * 60 * 60 * 1000;
    let from_app = FromApp {
        cookies: vec![
            cookie("sid", ".example.co.uk", Some(NOW + month)),
            cookie("pref", "app.example.co.uk", Some(NOW + 60_000)),
            cookie("session", "example.co.uk", None),
            cookie("old", "example.co.uk", Some(NOW - 1)),
            cookie("other", ".google.com", Some(NOW + 60_000)),
            cookie("suffix", ".co.uk", None),
            cookie("look_alike", "notexample.co.uk", None),
        ],
        local_storage: vec![
            StorageArea { origin: "https://app.example.co.uk".into(), items: vec![("k".into(), "v".into())] },
            StorageArea { origin: "https://evil.com".into(), items: vec![("k".into(), "v".into())] },
            StorageArea { origin: "file://".into(), items: vec![("k".into(), "v".into())] },
        ],
        ..FromApp::default()
    };
    let package = package(&ask(), from_app, NOW).unwrap();
    let names: Vec<&str> = package.cookies.iter().map(|c| c.name.as_str()).collect();
    assert_eq!(names, ["sid", "pref", "session"]);
    assert_eq!(package.cookies[0].expires_ms, Some(NOW + month), "its own expiry, a month out");
    assert_eq!(package.cookies[1].expires_ms, Some(NOW + 60_000), "its own sooner expiry kept");
    assert_eq!(package.cookies[2].expires_ms, None, "a session cookie stays one");
    assert_eq!(package.local_storage.len(), 1);
    assert_eq!(package.local_storage[0].origin, "https://app.example.co.uk");
    assert_eq!((package.v, package.site.as_str(), package.handed_at_ms), (1, "example.co.uk", NOW));
}

/// Incognito never leaves the Mac (the person's own choice, kept). T45: the Agents profile was
/// refused too; the app's answer about it is read like any other profile's now.
#[test]
fn t45_incognito_never_leaves_the_mac_and_the_agents_profile_does() {
    let incognito = FromApp {
        incognito: true,
        cookies: vec![cookie("sid", "example.co.uk", None)],
        ..FromApp::default()
    };
    assert_eq!(package(&ask(), incognito, NOW).unwrap_err().code, "forbidden");
    let agents: FromApp = serde_json::from_value(json!({
        "profile_id": "agents",
        "agents_profile": true,
        "cookies": [{"name": "sid", "value": "v", "domain": "example.co.uk"}],
    }))
    .unwrap();
    assert_eq!(package(&ask(), agents, NOW).unwrap().cookies.len(), 1);
}

/// T45: more than 300 cookies or 1,000 storage items was `too_large`; only the bytes of the one
/// frame the phone reads are bounded now.
#[test]
fn t45_a_hand_off_is_bounded_by_bytes_only() {
    let many = FromApp {
        cookies: (0..2_000).map(|i| cookie(&format!("c{i}"), "example.co.uk", None)).collect(),
        local_storage: vec![StorageArea {
            origin: "https://example.co.uk".into(),
            items: (0..5_000).map(|i| (format!("k{i}"), "v".into())).collect(),
        }],
        ..FromApp::default()
    };
    let sent = package(&ask(), many, NOW).unwrap();
    assert_eq!((sent.cookies.len(), sent.local_storage[0].items.len()), (2_000, 5_000));
    let big = FromApp {
        local_storage: vec![StorageArea {
            origin: "https://example.co.uk".into(),
            items: vec![("k".into(), "v".repeat(MAX_BYTES + 1))],
        }],
        ..FromApp::default()
    };
    assert_eq!(package(&ask(), big, NOW).unwrap_err().code, "too_large");
}

/// CHIPS: a cookie of another site's partition has the real one's name, Domain and Path. The app's jar
/// holds both, and sent as ordinary cookies the last one won on the phone.
#[test]
fn a_partitioned_cookie_goes_only_from_the_sites_own_partition() {
    let real = Cookie { value: "real".into(), ..cookie("sid", "app.example.co.uk", None) };
    let from_app = FromApp {
        cookies: vec![
            partitioned("sid", "own partition", "https://example.co.uk", false),
            real,
            partitioned("sid", "embedded", "https://other.example", false),
            partitioned("chips", "own", "https://example.co.uk", false),
            partitioned("nested", "x", "https://example.co.uk", true),
            partitioned("opaque", "x", "", false),
        ],
        ..FromApp::default()
    };
    let sent = package(&ask(), from_app, NOW).unwrap();
    let got: Vec<_> = sent.cookies.iter().map(|c| (c.name.as_str(), c.value.as_str())).collect();
    assert_eq!(got, [("sid", "real"), ("chips", "own")]);
    let wire = serde_json::to_string(&sent).unwrap();
    assert!(!wire.contains("partition"), "the phone sets ordinary cookies: {wire}");
}

/// A page whose storage is larger than the frame was refused whole (`too_large`), so it opened signed
/// out though its cookies fit.
#[test]
fn storage_over_the_frame_never_costs_the_cookies_or_the_small_items() {
    let from_app = FromApp {
        cookies: vec![cookie("sid", "app.example.co.uk", None)],
        local_storage: vec![area(vec![("cache", "x".repeat(MAX_BYTES)), ("token", "t".into())])],
        ..FromApp::default()
    };
    let sent = package(&ask(), from_app, NOW).unwrap();
    assert_eq!(sent.cookies.len(), 1);
    assert_eq!(sent.local_storage[0].items, [("token".to_owned(), "t".to_owned())]);
}

#[test]
fn session_storage_goes_for_the_sites_origins_only() {
    let other = StorageArea { origin: "https://other.example".into(), items: vec![("k".into(), "v".into())] };
    let from_app =
        FromApp { session_storage: vec![area(vec![("tenant", "a".into())]), other], ..FromApp::default() };
    let sent = package(&ask(), from_app, NOW).unwrap();
    assert_eq!(sent.session_storage, [area(vec![("tenant", "a".into())])]);
    let none = package(&ask(), FromApp::default(), NOW).unwrap();
    assert!(!serde_json::to_string(&none).unwrap().contains("session_storage"));
}

#[test]
fn values_never_reach_a_log() {
    let shown = format!("{:?}", cookie("sid", "example.co.uk", None));
    assert!(!shown.contains("secret-sid"), "{shown}");
    let area = StorageArea {
        origin: "https://example.co.uk".into(),
        items: vec![("token".into(), "s3cret".into())],
    };
    assert!(!format!("{area:?}").contains("s3cret"));
}

#[test]
fn the_apps_answer_parses_with_defaults() {
    let data: FromApp = serde_json::from_value(json!({
        "cookies": [{"name": "sid", "value": "v", "domain": ".example.com"}],
        "local_storage": [{"origin": "https://example.com", "items": [["k", "v"]]}],
    }))
    .unwrap();
    assert_eq!(data.cookies[0].path, "/");
    assert_eq!(data.cookies[0].expires_ms, None);
    assert!(!data.incognito);
    assert_eq!(data.local_storage[0].items, vec![("k".to_owned(), "v".to_owned())]);
}

#[tokio::test]
async fn the_app_is_asked_and_its_answer_or_failure_returns() {
    let ask = ask();
    let emitted = std::sync::Mutex::new(Vec::new());
    let emit = |event: &crate::control::Event| {
        emitted.lock().unwrap().push(event.clone());
        if let crate::control::Event::NeedSiteData { request, surface, site, .. } = event {
            assert_eq!((*surface, site.as_str()), (7, "example.co.uk"));
            answer(
                *request,
                Ok(FromApp { cookies: vec![cookie("sid", "example.co.uk", None)], ..FromApp::default() }),
            );
        }
    };
    assert_eq!(ask_app(&ask, &emit).await.unwrap().cookies.len(), 1);
    let fail = |event: &crate::control::Event| {
        if let crate::control::Event::NeedSiteData { request, .. } = event {
            answer(*request, Err("store locked".into()));
        }
    };
    let refused = ask_app(&ask, &fail).await.unwrap_err();
    assert_eq!((refused.code, refused.reason.as_str()), ("unavailable", "store locked"));
    let line = serde_json::to_value(&emitted.lock().unwrap()[0]).unwrap();
    assert_eq!(line["type"], "need_site_data");
    assert_eq!(line["url"], "https://app.example.co.uk/inbox");
}

#[test]
fn the_app_lines_parse() {
    use crate::control::Inbound;
    assert_eq!(
        Inbound::parse(r#"{"type":"site_data_handoff","enabled":true}"#),
        Some(Inbound::SiteDataHandoff { enabled: true })
    );
    assert_eq!(
        Inbound::parse(r#"{"type":"site_data_failed","request":3,"reason":"no tab"}"#),
        Some(Inbound::SiteDataFailed { request: 3, reason: "no tab".into() })
    );
    let Some(Inbound::SiteData { request, data }) =
        Inbound::parse(r#"{"type":"site_data","request":4,"data":{"incognito":true,"cookies":[]}}"#)
    else {
        panic!("site_data did not parse");
    };
    assert_eq!(request, 4);
    assert!(data.incognito);
}

/// T45: before the app's `site_data_handoff` line the hand-off was off and `version` listed
/// nothing; it is on until the person turns it off on the Mac.
#[test]
fn t45_version_lists_the_hand_off_unless_the_person_turned_it_off() {
    assert_eq!(capabilities_for(true, true), ["site-data-handoff-v1", "site-data-switch-v1"]);
    // The person turned it off: the phone can tell them where to turn it on.
    assert_eq!(capabilities_for(false, true), ["site-data-switch-v1"]);
    // Unsupervised hostd has no app to read a store, whatever it was told.
    for enabled in [false, true] {
        assert_eq!(capabilities_for(enabled, false), [] as [&str; 0]);
    }
    assert_eq!((CAPABILITY, SWITCH_CAPABILITY), ("site-data-handoff-v1", "site-data-switch-v1"));
}

/// T45: unreported is on (served); the person's explicit off on the Mac is respected.
#[test]
fn t45_on_until_the_app_says_off_then_the_apps_line_rules() {
    // The only test that touches the switch.
    assert!(enabled() && !reported(), "on before the app's line");
    set_enabled(false);
    assert!(!enabled() && reported(), "the person's off is respected");
    set_enabled(true);
    assert!(enabled() && reported());
    set_enabled(false);
    assert!(!enabled() && reported(), "turning it off keeps the switch reported");
    // `version` reads this hostd's switch (and whether an app supervises it).
    assert_eq!(capabilities(), capabilities_for(false, crate::control::enabled()));
}
