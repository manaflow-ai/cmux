use super::*;

const WEB: &str = "https://cmux.com";
const PROJECT: &str = "1467bed0-8522-45ee-a8d8-055de324118c";

fn facts(url: &str) -> Facts {
    Facts {
        auth_web_origin: WEB.to_owned(),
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
        let Plan::Handoff { mint, exchange_url, exchange_headers, after: planned } =
            plan(&facts(url))
        else {
            panic!("{url} opened without a handoff");
        };
        assert_eq!(planned, after, "{url}");
        assert_eq!(mint.url, "https://cmux.com/api/auth/session-handoff");
        assert_eq!(mint.body["recipient"]["bundleId"], "com.cmuxterm.app.nightly");
        assert_eq!(mint.body["recipient"]["tag"], "web");
        assert_eq!(exchange_url, "https://cmux.com/handler/app-session-handoff");
        assert!(
            exchange_headers.contains(&("x-cmux-app-session-handoff".to_owned(), "1".to_owned()))
        );
        assert!(
            exchange_headers
                .contains(&("x-cmux-app-session-response".to_owned(), "cookies".to_owned()))
        );
    }
}

#[test]
fn a_staging_build_hands_off_to_its_own_web_origin_only() {
    let mut staging = facts("https://cmux-staging.vercel.app/dashboard");
    staging.auth_web_origin = "https://cmux-staging.vercel.app/".to_owned();
    assert!(matches!(
        plan(&staging),
        Plan::Handoff { ref exchange_url, .. } if exchange_url == "https://cmux-staging.vercel.app/handler/app-session-handoff"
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
fn the_handoff_route_itself_never_hands_off() {
    for url in [
        "https://cmux.com/handler/app-session-handoff",
        "https://cmux.com/handler/app-session-handoff?after=%2F",
    ] {
        assert_eq!(reason(plan(&facts(url))), Some(Plain::HandoffPage), "{url}");
    }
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
fn the_exchange_form_encodes_every_value() {
    assert_eq!(
        exchange_form("/dashboard/billing?team=a b&x=1", "acc.ess+/=", "ref~resh"),
        "after=%2Fdashboard%2Fbilling%3Fteam%3Da+b%26x%3D1&access_token=acc.ess%2B%2F%3D&refresh_token=ref%7Eresh"
    );
}

#[test]
fn only_a_ready_204_is_a_handed_off_session() {
    assert!(exchange_answer(204, Some("ready")));
    assert!(exchange_answer(204, Some(" Ready ")));
    for (status, header) in [
        (204, None),
        (204, Some("")),
        (200, Some("ready")),
        (303, Some("ready")),
        (401, None),
        (429, None),
        (503, None),
    ] {
        assert!(!exchange_answer(status, header), "{status} {header:?}");
    }
}

#[test]
fn the_plan_reads_as_the_app_expects() {
    let json = serde_json::to_value(plan(&facts("https://cmux.com/pricing"))).unwrap();
    assert_eq!(json["kind"], "handoff");
    assert_eq!(json["after"], "/pricing");
    assert_eq!(json["mint"]["method"], "POST");
    assert_eq!(json["exchangeHeaders"][0], serde_json::json!(["x-cmux-app-session-handoff", "1"]));
    let plain = serde_json::to_value(plan(&facts("https://example.com/"))).unwrap();
    assert_eq!(plain, serde_json::json!({"kind": "plain", "reason": "otherSite"}));
}

#[test]
fn the_web_s_session_cookies_read_as_the_profile_stores_them() {
    let now = 1_800_000_000;
    let refresh = format!(
        "__Host-hexclave-refresh-{PROJECT}--default=%7B%22refresh_token%22%3A%22r%22%7D; Path=/; Max-Age=2592000; Expires=Wed, 31 Dec 2026 00:00:00 GMT; Secure; SameSite=lax"
    );
    let access =
        "hexclave-access=%5B%22r%22%2C%22a%22%5D; Path=/; Max-Age=86400; Secure; SameSite=Lax"
            .to_owned();
    let got = cookies(&[access, refresh], now);
    assert_eq!(got.len(), 2);
    assert_eq!(got[0].name, "hexclave-access");
    assert_eq!(got[0].expires_at, Some(now + 86_400));
    assert_eq!(got[0].same_site.as_deref(), Some("lax"));
    assert!(got[0].secure && !got[0].http_only && got[0].domain.is_none());
    assert_eq!(got[1].name, format!("__Host-hexclave-refresh-{PROJECT}--default"));
    assert_eq!(got[1].value, "%7B%22refresh_token%22%3A%22r%22%7D");
    assert_eq!(got[1].expires_at, Some(now + 2_592_000));
    assert!(has_web_session(&got.iter().map(|c| c.name.clone()).collect::<Vec<_>>(), PROJECT));
}

#[test]
fn deletes_broken_prefixes_and_junk_are_no_cookies() {
    for header in [
        "hexclave-access=; Path=/; Max-Age=0",
        "hexclave-access=x; Max-Age=-1",
        "__Host-a=b; Path=/; Max-Age=60",
        "__Host-a=b; Path=/x; Secure",
        "__Host-a=b; Path=/; Secure; Domain=cmux.com",
        "=b; Secure",
        "no-equals-sign",
        "a b=c",
        "a=b; Max-Age=soon",
    ] {
        assert_eq!(parse_set_cookie(header, 0), None, "{header}");
    }
    let session = parse_set_cookie("s=1; HttpOnly; Domain=.CMUX.com; SameSite=weird", 0).unwrap();
    assert_eq!(session.domain.as_deref(), Some(".cmux.com"));
    assert_eq!(
        (session.http_only, session.same_site, session.expires_at, session.path.as_str()),
        (true, None, None, "/")
    );
    let twice = cookies(&["a=1".to_owned(), "a=2".to_owned()], 0);
    assert_eq!((twice.len(), twice[0].value.as_str()), (1, "2"));
}
