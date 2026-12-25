//! Seeded secrets through the cloud API's one HTTP session, on the wire (cmux_egress::capture):
//! under `owner` and `worker` auth the refresh token never leaves, and the credential goes only
//! in `Authorization` (RULE cx-kvmz, hq-84: no other header, query or path part may carry it).
//! The one exception is `owner.account`, which also hands the credential on in
//! `x-cmux-account-token` (the control plane's model route requires it; account.rs): its case
//! checks the credential goes in exactly those two headers, nowhere else, and never in a query.
//! tests/egress_seeded.json names this test for the `cmux_cloud_api::http` gate site.

use std::time::Duration;

use cmux_egress::capture;
use serde_json::json;
use zeroize::Zeroizing;

use super::{Auth, Body, Http};
use crate::Request;

const HOST: &str = "cloud-api.cmux.dev";

fn seeded(auth: Auth, tag: &str) -> Request {
    Request {
        call: "seeded".into(),
        api: format!("https://{HOST}"),
        auth,
        credential: format!("SEEDcredential-{tag}"),
        refresh: Some(format!("SEEDrefresh-{tag}")),
        team: Some("team-seeded".into()),
        app_version: Some("cmux-next".into()),
        local_only: false,
        cloud_backend: None,
        args: serde_json::Map::new(),
    }
}

#[test]
fn seeded_secrets_go_only_where_the_rule_allows() {
    capture::install().unwrap();
    // A client another test built before the install does not trust the capture server; one built
    // from here on does.
    super::SHARED_CLIENTS.lock().unwrap().clear();
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    for (auth, tag) in [(Auth::Owner, "owner-7d1e"), (Auth::Worker, "worker-3b9a")] {
        let request = seeded(auth, tag);
        let http = Http::new(&request).unwrap();
        let url = http.url(&["v1", "seeded", tag], &[]);
        let wait = Duration::from_secs(20);
        runtime
            .block_on(http.send(
                reqwest::Method::POST,
                url.clone(),
                Some(Body::Json(json!({"n": 1}))),
                Some("idem-1"),
                wait,
                "seeded",
            ))
            .unwrap();
        let bytes = Zeroizing::new(b"line\n".to_vec());
        runtime
            .block_on(http.send(
                reqwest::Method::PUT,
                url,
                Some(Body::Bytes(bytes, "application/octet-stream")),
                None,
                wait,
                "seeded",
            ))
            .unwrap();

        let sent: Vec<_> = capture::requests_to(HOST)
            .into_iter()
            .filter(|r| r.target.starts_with(&format!("/v1/seeded/{tag}")))
            .collect();
        assert_eq!(sent.len(), 2, "{sent:?}");
        let refresh = format!("SEEDrefresh-{tag}");
        assert!(capture::leaks(&refresh).is_empty(), "{:?}", capture::leaks(&refresh));
        let credential = format!("SEEDcredential-{tag}");
        let places = capture::leaks(&credential);
        assert_eq!(places.len(), 2, "{places:?}");
        assert!(places.iter().all(|p| p.ends_with(": header authorization")), "{places:?}");
        for request in &sent {
            assert!(!request.target.contains('?'), "no query: {}", request.target);
            let names: Vec<&str> = request.headers.iter().map(|(n, _)| n.as_str()).collect();
            for name in &names {
                assert!(
                    [
                        "authorization",
                        "content-type",
                        "content-length",
                        crate::session::TEAM_HEADER,
                        "x-cmux-build-space",
                        "idempotency-key",
                        "user-agent",
                        "accept",
                        "host",
                    ]
                    .iter()
                    .any(|allowed| allowed.eq_ignore_ascii_case(name)),
                    "{name} is not a header the rule allows: {names:?}"
                );
            }
        }
    }
    account_sends_the_credential_in_its_two_headers_only(&runtime);
}

/// `owner.account` through the whole call (`crate::perform`), a read and a write: the credential
/// goes in `Authorization` and `x-cmux-account-token` of each request and nowhere else, the refresh
/// token nowhere, and no request has a query.
fn account_sends_the_credential_in_its_two_headers_only(runtime: &tokio::runtime::Runtime) {
    let tag = "account-5c2f";
    let mut request = seeded(Auth::Owner, tag);
    request.call = "owner.account".into();
    for args in [
        json!({"method": "GET", "path": "v1/model-route/inference"}),
        json!({"method": "PUT", "path": "v1/model-route/retention", "body": {"consent": true}}),
    ] {
        request.args = args.as_object().unwrap().clone();
        let answer = runtime.block_on(crate::perform(&request, Zeroizing::new(Vec::new())));
        assert_eq!(answer.unwrap(), json!({"status": 200, "body": "{}"}));
    }

    let sent: Vec<_> = capture::requests_to(HOST)
        .into_iter()
        .filter(|r| r.target.starts_with("/v1/model-route/"))
        .collect();
    assert_eq!(sent.len(), 2, "{sent:?}");
    let refresh = format!("SEEDrefresh-{tag}");
    assert!(capture::leaks(&refresh).is_empty(), "{:?}", capture::leaks(&refresh));
    let credential = format!("SEEDcredential-{tag}");
    let mut places = capture::leaks(&credential);
    places.sort();
    assert_eq!(
        places,
        [
            format!("{HOST} GET /v1/model-route/inference: header authorization"),
            format!("{HOST} GET /v1/model-route/inference: header x-cmux-account-token"),
            format!("{HOST} PUT /v1/model-route/retention: header authorization"),
            format!("{HOST} PUT /v1/model-route/retention: header x-cmux-account-token"),
        ]
    );
    for request in &sent {
        assert!(!request.target.contains('?'), "no query: {}", request.target);
        let names: Vec<&str> = request.headers.iter().map(|(n, _)| n.as_str()).collect();
        for name in &names {
            assert!(
                [
                    "authorization",
                    crate::account::ACCOUNT_TOKEN_HEADER,
                    "content-type",
                    "content-length",
                    crate::session::TEAM_HEADER,
                    "x-cmux-build-space",
                    "user-agent",
                    "accept",
                    "host",
                ]
                .iter()
                .any(|allowed| allowed.eq_ignore_ascii_case(name)),
                "{name} is not a header owner.account may send: {names:?}"
            );
        }
    }
}

#[test]
fn worker_error_preserves_flat_and_nested_platform_refusals() {
    let flat = json!({"_tag": "OwnerUnreachable", "code": "owner.unreachable",
        "message": "owner reset", "retryable": true, "retryAfterSeconds": 9});
    let nested = json!({"error": flat});
    for body in [&flat, &nested] {
        assert_eq!(
            super::worker_error(503, Some(body)),
            crate::Failure::Http {
                status: 503,
                code: Some("owner.unreachable".into()),
                message: Some("owner reset".into()),
                action: None,
                trace_id: None,
                retryable: Some(true),
                retry_after_s: Some(9),
            }
        );
    }
    assert_eq!(super::worker_error(502, None), crate::Failure::http(502, None, None));
    let legacy = json!({"error": {"code": "auth.invalid", "message": "sign in"}});
    assert_eq!(
        super::worker_error(401, Some(&legacy)),
        crate::Failure::http(401, Some("auth.invalid".into()), Some("sign in".into()))
    );
}

/// Calls share one client pair per build space, so a Cloud call reuses the last call's
/// connection and TLS session instead of building a pool and handshaking each time.
#[test]
fn calls_share_one_client_per_build_space() {
    let space = reqwest::header::HeaderMap::new();
    super::shared_clients(space.clone()).unwrap();
    let count =
        || super::SHARED_CLIENTS.lock().unwrap().iter().filter(|(key, _)| *key == space).count();
    assert_eq!(count(), 1);
    for _ in 0..5 {
        super::shared_clients(space.clone()).unwrap();
    }
    assert_eq!(count(), 1, "a call built a second client for the same build space");

    let mut other = reqwest::header::HeaderMap::new();
    other.insert("x-cmux-build-space", "dev-shared-client-test".parse().unwrap());
    super::shared_clients(other.clone()).unwrap();
    super::shared_clients(other.clone()).unwrap();
    let others =
        super::SHARED_CLIENTS.lock().unwrap().iter().filter(|(key, _)| *key == other).count();
    assert_eq!(others, 1, "a second build space gets its own client, once");
}

/// `owner.account`'s x-cmux-account-token is marked sensitive, as `bearer_auth` marks
/// Authorization; another named header is not.
#[test]
fn the_account_token_header_is_marked_sensitive() {
    let token =
        super::named_value(crate::account::ACCOUNT_TOKEN_HEADER, "SEEDcredential-9e4a").unwrap();
    assert!(token.is_sensitive());
    assert_eq!(format!("{token:?}"), "Sensitive");
    let accept = super::named_value("accept", "application/json").unwrap();
    assert!(!accept.is_sensitive());
}
