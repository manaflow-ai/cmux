use super::*;

const WEB: &str = "https://cmux.com";
const PLATFORM: &str = "https://platform.cmux.example";
const PROJECT: &str = "1467bed0-8522-45ee-a8d8-055de324118c";

fn facts(url: &str) -> Facts {
    Facts {
        auth_web_origin: WEB.to_owned(),
        platform_origin: Some(PLATFORM.to_owned()),
        url: url.to_owned(),
        signed_in: true,
        stack_project_id: PROJECT.to_owned(),
        bundle_id: "com.cmuxterm.app.nightly".to_owned(),
        cookie_names: vec![],
    }
}

fn reason(plan: Plan) -> Option<Plain> {
    match plan {
        Plan::Plain { reason } => Some(reason),
        Plan::Handoff { .. } => None,
    }
}

// The walkthrough's bug: a signed-in app opened the dashboard and the web asked for a sign-in.
#[test]
fn a_signed_in_app_hands_its_session_to_every_page_of_the_site() {
    for (url, after) in [
        ("https://cmux.com/dashboard/billing?team=team_1", "/dashboard/billing?team=team_1"),
        ("https://cmux.com/dashboard/teams/new", "/dashboard/teams/new"),
        ("https://cmux.com/pricing", "/pricing"),
        (
            "https://cmux.com/api/billing/checkout?plan=next_pro",
            "/api/billing/checkout?plan=next_pro",
        ),
        ("https://cmux.com/docs#cloud", "/docs#cloud"),
        ("https://cmux.com", "/"),
    ] {
        let Plan::Handoff { session_url, page, after: planned } = plan(&facts(url)) else {
            panic!("{url} opened without a handoff");
        };
        assert_eq!(planned, after, "{url}");
        assert_eq!(session_url, "https://platform.cmux.example/v1/web-session");
        // The platform is asked for the page as an absolute URL of the web origin, whatever form the link had.
        assert_eq!(page, format!("https://cmux.com{after}"), "{url}");
    }
}

#[test]
fn a_staging_build_hands_off_to_its_own_web_origin_only() {
    let mut staging = facts("https://cmux-staging.vercel.app/dashboard");
    staging.auth_web_origin = "https://cmux-staging.vercel.app/".to_owned();
    assert!(matches!(
        plan(&staging),
        Plan::Handoff { ref page, .. } if page == "https://cmux-staging.vercel.app/dashboard"
    ));
    staging.url = "https://cmux.com/dashboard".to_owned();
    assert_eq!(reason(plan(&staging)), Some(Plain::OtherSite));
}

#[test]
fn other_sites_and_lookalikes_open_as_they_are() {
    for url in [
        "https://github.com/manaflow-ai/cmux",
        "https://cmux.com.evil.example/dashboard",
        "https://evil.example/?u=https://cmux.com",
        "http://cmux.com/dashboard",
        "https://cmux.com:8443/dashboard",
        "https://user:pw@cmux.com/dashboard",
        "https://docs.cmux.com/",
        "cmux.com/dashboard",
        "",
    ] {
        assert_eq!(reason(plan(&facts(url))), Some(Plain::OtherSite), "{url}");
    }
}

#[test]
fn signed_out_or_already_signed_in_on_the_web_opens_as_it_is() {
    let mut signed_out = facts("https://cmux.com/dashboard");
    signed_out.signed_in = false;
    assert_eq!(reason(plan(&signed_out)), Some(Plain::SignedOut));

    for name in [
        format!("__Host-hexclave-refresh-{PROJECT}--default"),
        format!("hexclave-refresh-{PROJECT}--default"),
        format!("stack-refresh-{PROJECT}"),
    ] {
        let mut signed_in = facts("https://cmux.com/dashboard");
        signed_in.cookie_names = vec!["hexclave-access".to_owned(), name.clone()];
        assert_eq!(reason(plan(&signed_in)), Some(Plain::AlreadySignedIn), "{name}");
    }
    // The access cookie alone, or another project's session, is no session for this build.
    let mut other = facts("https://cmux.com/dashboard");
    other.cookie_names = vec![
        "hexclave-access".to_owned(),
        "__Host-hexclave-refresh-other-project--default".to_owned(),
    ];
    assert!(matches!(plan(&other), Plan::Handoff { .. }));
    assert!(!has_web_session(&[format!("__Host-hexclave-refresh-{PROJECT}x--default")], PROJECT));
    assert!(!has_web_session(&[format!("__Host-hexclave-refresh-{PROJECT}--default")], ""));
}

#[test]
fn the_sign_in_handler_itself_never_hands_off() {
    for url in [
        "https://cmux.com/handler/app-session-handoff",
        "https://cmux.com/handler/app-session-handoff?after=%2F",
        "https://cmux.com/handler/sign-in?after_auth_return_to=%2Fdashboard",
        "https://cmux.com/HANDLER/sign-out",
        "https://cmux.com/handler",
    ] {
        assert_eq!(reason(plan(&facts(url))), Some(Plain::HandoffPage), "{url}");
    }
    assert!(matches!(plan(&facts("https://cmux.com/handlers")), Plan::Handoff { .. }));
}

// The app's tokens go to cmux's platform only: an https origin, or a local one.
#[test]
fn a_build_with_no_platform_or_an_unsafe_one_opens_the_page_as_it_is() {
    for platform in [
        None,
        Some(""),
        Some("http://platform.cmux.example"),
        Some("https://user:pw@platform.cmux.example"),
        Some("https://platform.cmux.example/v1"),
        Some("https://platform.cmux.example?x=1"),
        Some("platform.cmux.example"),
    ] {
        let mut build = facts("https://cmux.com/dashboard");
        build.platform_origin = platform.map(str::to_owned);
        assert_eq!(reason(plan(&build)), Some(Plain::NoPlatform), "{platform:?}");
    }
    let mut local = facts("https://cmux.com/dashboard");
    local.platform_origin = Some("http://localhost:8788/".to_owned());
    assert!(matches!(
        plan(&local),
        Plan::Handoff { ref session_url, .. } if session_url == "http://localhost:8788/v1/web-session"
    ));
}

#[test]
fn a_local_web_over_http_hands_off_on_loopback_only() {
    let mut local = facts("http://localhost:3000/dashboard");
    local.auth_web_origin = "http://localhost:3000".to_owned();
    assert!(matches!(plan(&local), Plan::Handoff { .. }));
    let mut plain_http = facts("http://cmux.test/dashboard");
    plain_http.auth_web_origin = "http://cmux.test".to_owned();
    assert_eq!(reason(plan(&plain_http)), Some(Plain::OtherSite));
}

#[test]
fn the_plan_reads_as_the_app_expects() {
    let json = serde_json::to_value(plan(&facts("https://cmux.com/pricing"))).unwrap();
    assert_eq!(
        json,
        serde_json::json!({
            "kind": "handoff", "sessionUrl": "https://platform.cmux.example/v1/web-session",
            "page": "https://cmux.com/pricing", "after": "/pricing"
        })
    );
    let plain = serde_json::to_value(plan(&facts("https://example.com/"))).unwrap();
    assert_eq!(plain, serde_json::json!({"kind": "plain", "reason": "otherSite"}));
    // The app's own request, with and without the platform's origin.
    let facts: Facts = serde_json::from_value(serde_json::json!({
        "authWebOrigin": WEB, "url": "https://cmux.com/pricing", "signedIn": true, "stackProjectId": PROJECT,
        "bundleId": "com.cmuxterm.app.nightly", "cookieNames": []
    }))
    .unwrap();
    assert_eq!(facts.platform_origin, None);
}

fn answer(cookies: serde_json::Value) -> Vec<u8> {
    serde_json::to_vec(&serde_json::json!({"after": "/pricing", "expires_at": "2026-12-08T00:00:00.000Z", "cookies": cookies})).unwrap()
}

fn session(refresh_name: &str) -> serde_json::Value {
    serde_json::json!([
        {"name": "hexclave-access", "value": "%5B%22r%22%2C%22a%22%5D", "path": "/", "secure": true,
         "http_only": false, "same_site": "lax", "max_age": 86_400},
        {"name": refresh_name, "value": "%7B%22refresh_token%22%3A%22r%22%7D", "path": "/", "secure": true,
         "http_only": false, "same_site": "lax", "max_age": 604_800},
    ])
}

#[test]
fn the_platform_s_session_cookies_read_as_the_profile_stores_them() {
    let now = 1_800_000_000;
    let refresh = format!("__Host-hexclave-refresh-{PROJECT}--default");
    let got = session_answer(200, &answer(session(&refresh)), PROJECT, now).unwrap();
    assert_eq!(got.len(), 2);
    assert_eq!(got[0].name, "hexclave-access");
    assert_eq!(got[0].value, "%5B%22r%22%2C%22a%22%5D");
    assert_eq!(got[0].expires_at, Some(now + 86_400));
    assert_eq!(got[0].same_site.as_deref(), Some("lax"));
    assert!(got[0].secure && !got[0].http_only && got[0].domain.is_none() && got[0].path == "/");
    assert_eq!(got[1].name, refresh);
    assert_eq!(got[1].value, "%7B%22refresh_token%22%3A%22r%22%7D");
    assert_eq!(got[1].expires_at, Some(now + 604_800));
    // As the app decodes it.
    let json = serde_json::to_value(&got[1]).unwrap();
    assert_eq!(json["httpOnly"], false);
    assert_eq!(json["sameSite"], "lax");
    assert_eq!(json["expiresAt"], now + 604_800);
    assert_eq!(json["domain"], serde_json::Value::Null);
}

#[test]
fn an_answer_without_the_session_or_with_a_bad_cookie_is_no_handoff() {
    let refresh = format!("__Host-hexclave-refresh-{PROJECT}--default");
    let good = answer(session(&refresh));
    // Only a 200 carries a session: a refusal's body is never read as one.
    for status in [204, 400, 401, 404, 429, 503] {
        assert!(session_answer(status, &good, PROJECT, 0).is_none(), "{status}");
    }
    // Another project's session, the access cookie alone, no cookies, or not JSON.
    assert!(session_answer(200, &good, "another-project", 0).is_none());
    assert!(
        session_answer(200, &answer(session("__Host-hexclave-refresh-other--default")), PROJECT, 0)
            .is_none()
    );
    assert!(
        session_answer(200, &answer(serde_json::json!([session(&refresh)[0]])), PROJECT, 0)
            .is_none()
    );
    assert!(session_answer(200, &answer(serde_json::json!([])), PROJECT, 0).is_none());
    assert!(session_answer(200, b"<html>", PROJECT, 0).is_none());
    assert!(session_answer(200, br#"{"error":{"code":"x"}}"#, PROJECT, 0).is_none());
    // One bad cookie refuses the whole answer: a delete, a broken prefix, a header injection, a flood.
    let bad = |edit: &dyn Fn(&mut serde_json::Value)| {
        let mut cookies = session(&refresh);
        edit(&mut cookies);
        session_answer(200, &answer(cookies), PROJECT, 0).is_none()
    };
    assert!(bad(&|c| c[1]["max_age"] = 0.into()));
    assert!(bad(&|c| c[1]["max_age"] = (-1).into()));
    assert!(bad(&|c| c[1]["secure"] = false.into()));
    assert!(bad(&|c| c[1]["path"] = "/x".into()));
    assert!(bad(&|c| c[0]["path"] = "x".into()));
    assert!(bad(&|c| c[0]["name"] = "a b".into()));
    assert!(bad(&|c| c[0]["name"] = "a=b".into()));
    assert!(bad(&|c| c[0]["name"] = "".into()));
    assert!(bad(&|c| c[0]["value"] = "x; Domain=evil.example".into()));
    assert!(bad(&|c| c[0]["value"] = "x\r\nset-cookie: y=1".into()));
    assert!(bad(&|c| {
        let one = c[0].clone();
        c.as_array_mut().unwrap().extend(std::iter::repeat_n(one, 8));
    }));
    // A value the web does not know reads as no SameSite; a repeated name keeps the last.
    let mut cookies = session(&refresh);
    cookies[0]["same_site"] = "weird".into();
    let mut again = cookies[0].clone();
    again["value"] = "second".into();
    cookies.as_array_mut().unwrap().push(again);
    let got = session_answer(200, &answer(cookies), PROJECT, 0).unwrap();
    assert_eq!(got.len(), 2);
    let access = got.iter().find(|cookie| cookie.name == "hexclave-access").unwrap();
    assert_eq!((access.value.as_str(), access.same_site.as_deref()), ("second", None));
}
