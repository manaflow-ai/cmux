use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

use crate::me_flags::{
    MeFlagsError, MeFlagsResponse, fetch_me_flags, patch_me_flags, reset_me_flags,
};

async fn mock_server(
    status: u16,
    body: String,
) -> (String, Arc<Mutex<Vec<(String, String, String)>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let addr = listener.local_addr().expect("addr");
    let recorded: Arc<Mutex<Vec<(String, String, String)>>> = Arc::new(Mutex::new(Vec::new()));
    let rec = Arc::clone(&recorded);
    tokio::spawn(async move {
        if let Ok((mut sock, _)) = listener.accept().await {
            let mut buf = vec![0u8; 16 * 1024];
            let n = sock.read(&mut buf).await.unwrap_or(0);
            let raw = String::from_utf8_lossy(&buf[..n]).into_owned();
            let (head, req_body) = raw.split_once("\r\n\r\n").unwrap_or((&raw, ""));
            let first = head.lines().next().unwrap_or("").to_owned();
            rec.lock().unwrap().push((first, head.to_owned(), req_body.to_owned()));
            let resp = format!(
                "HTTP/1.1 {status} OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = sock.write_all(resp.as_bytes()).await;
        }
    });
    (format!("http://{addr}"), recorded)
}

#[test]
fn deserializes_staff_and_normalizes_non_staff_fail_closed() {
    let staff_json = json!({
        "effective": { "cloud_backend": "v3", "cloud_v3_cow_branch": true },
        "staff_eligible": true,
        "personal_overrides": { "cloud_backend": "v3" },
        "definitions": [
            {
                "key": "cloud_backend",
                "type": "enum",
                "allowedValues": ["v1", "v3"],
                "defaultValue": "v1",
                "description": "Cloud VM backend generation",
                "staffOverridable": true
            },
            {
                "key": "cloud_v3_cow_branch",
                "type": "boolean",
                "defaultValue": false,
                "description": "Enable CoW branching",
                "staffOverridable": true
            }
        ],
        "sources": { "cloud_backend": "personal_override", "cloud_v3_cow_branch": "global" }
    });
    let staff = serde_json::from_value::<MeFlagsResponse>(staff_json).unwrap().normalized();
    assert!(staff.staff_eligible);
    assert_eq!(staff.personal_overrides.get("cloud_backend"), Some(&json!("v3")));
    assert_eq!(staff.definitions[0].allowed_values, vec!["v1", "v3"]);
    assert_eq!(staff.definitions[0].default_value, json!("v1"));
    assert!(staff.definitions[0].staff_overridable);
    assert_eq!(
        staff.sources.as_ref().and_then(|s| s.get("cloud_backend")).map(String::as_str),
        Some("personal_override")
    );

    // Non-staff payload fails closed even if personal_overrides/sources were unexpectedly present.
    let non_staff_json = json!({
        "effective": { "cloud_backend": "v1" },
        "staff_eligible": false,
        "personal_overrides": { "cloud_backend": "v3" },
        "definitions": [{ "key": "cloud_backend", "type": "enum", "allowedValues": ["v1", "v3"], "defaultValue": "v1" }],
        "sources": { "cloud_backend": "default" }
    });
    let non_staff = serde_json::from_value::<MeFlagsResponse>(non_staff_json).unwrap().normalized();
    assert!(!non_staff.staff_eligible);
    assert!(non_staff.personal_overrides.is_empty());
    assert!(non_staff.sources.is_none());
}

#[test]
fn parses_403_and_400_refusals_and_redacts_bearer() {
    let forbidden = MeFlagsError::from_http(
        403,
        r#"{"code":"flags.staff_required","message":"personal flag overrides require a verified @cmux.com staff account"}"#,
        "secret_tok_123",
    );
    assert!(forbidden.is_staff_required());
    assert_eq!(forbidden.status, 403);

    let invalid = MeFlagsError::from_http(
        400,
        r#"{"code":"flags.invalid","message":"unknown flag \"nope\" secret_tok_123"}"#,
        "secret_tok_123",
    );
    assert_eq!(invalid.status, 400);
    assert_eq!(invalid.code, "flags.invalid");
    assert!(!invalid.message.contains("secret_tok_123"));
}

#[tokio::test]
async fn fetch_patch_reset_and_error_responses_over_http() {
    let payload = json!({
        "effective": { "cloud_backend": "v3", "cloud_v3_cow_branch": false },
        "staff_eligible": true,
        "personal_overrides": { "cloud_backend": "v3" },
        "definitions": [],
        "sources": { "cloud_backend": "personal_override", "cloud_v3_cow_branch": "default" }
    })
    .to_string();

    let (origin, rec) = mock_server(200, payload.clone()).await;
    let got = fetch_me_flags(&origin, "tok_abc", Some("team_1")).await.unwrap();
    assert!(got.staff_eligible);
    let calls = rec.lock().unwrap();
    assert!(calls[0].0.starts_with("GET /v1/me/flags "));
    assert!(calls[0].1.to_ascii_lowercase().contains("authorization: bearer tok_abc"));
    assert!(calls[0].1.to_ascii_lowercase().contains("x-cmux-team: team_1"));

    let (origin2, rec2) = mock_server(200, payload.clone()).await;
    let mut overrides = BTreeMap::new();
    overrides.insert("cloud_backend".into(), json!("v3"));
    overrides.insert("cloud_v3_cow_branch".into(), Value::Null);
    let patched = patch_me_flags(&origin2, "tok_abc", None, &overrides).await.unwrap();
    assert_eq!(patched.effective.get("cloud_backend"), Some(&json!("v3")));
    let calls2 = rec2.lock().unwrap();
    assert!(calls2[0].0.starts_with("PATCH /v1/me/flags "));
    let sent: Value = serde_json::from_str(&calls2[0].2).unwrap();
    assert_eq!(
        sent,
        json!({ "overrides": { "cloud_backend": "v3", "cloud_v3_cow_branch": null } })
    );

    let (origin3, rec3) = mock_server(200, payload).await;
    let _ = reset_me_flags(&origin3, "tok_abc", None).await.unwrap();
    let calls3 = rec3.lock().unwrap();
    assert!(calls3[0].0.starts_with("DELETE /v1/me/flags "));

    let (origin4, _) = mock_server(
        403,
        r#"{"code":"flags.staff_required","message":"personal flag overrides require a verified @cmux.com staff account"}"#.into(),
    )
    .await;
    let err403 = patch_me_flags(&origin4, "tok_abc", None, &overrides).await.unwrap_err();
    assert!(err403.is_staff_required());

    let (origin5, _) = mock_server(
        400,
        r#"{"code":"flags.invalid","message":"flag \"cloud_backend\" must be one of: v1, v3"}"#
            .into(),
    )
    .await;
    let err400 = patch_me_flags(&origin5, "tok_abc", None, &overrides).await.unwrap_err();
    assert_eq!(err400.status, 400);
    assert_eq!(err400.code, "flags.invalid");

    // Reject non-loopback HTTP before making any request.
    let err = fetch_me_flags("http://example.com", "tok_abc", None).await.unwrap_err();
    assert_eq!(err.code, "flags.invalid");
}

#[tokio::test]
async fn rejects_bad_origins_and_oversized_responses() {
    for bad in [
        "https://api.cmux.com/prefix",
        "https://user:pass@api.cmux.com",
        "https://api.cmux.com?x=1",
        "https://api.cmux.com#frag",
        "https://api.cmux.com\r\nX-Bad: 1",
        "https://.",
        "http://example.com",
    ] {
        let err = fetch_me_flags(bad, "tok_abc", None).await.unwrap_err();
        assert_eq!(err.code, "flags.invalid", "expected invalid for {bad}");
    }
    let huge = "x".repeat(257 * 1024);
    let (origin, _) = mock_server(200, huge).await;
    let err = fetch_me_flags(&origin, "tok_abc", None).await.unwrap_err();
    assert_eq!(err.code, "flags.transport");
    assert!(err.message.contains("too large"));
}

/// Seeded secrets through `/v1/me/flags` (`GET`, `PATCH`, `DELETE`) on the wire
/// (`cmux_egress::capture`): the bearer rides only in `Authorization`, the team only in
/// `x-cmux-team` (omitted when `None`), and override values only in the `PATCH` body, never in
/// a URL or unexpected header. `tests/egress_seeded.json` names this test for the
/// `cmux_cloud_api::me_flags` gate site.
#[test]
fn seeded_secrets_ride_only_in_authorization_and_team_header() {
    use cmux_egress::capture;

    const HOST: &str = "cloud-api.cmux.dev";
    capture::install().unwrap();
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();

    let origin = format!("https://{HOST}");
    let bearer = "SEEDmeFlagsBearer-8c4e";
    let team = "SEEDmeFlagsTeam-3f91";
    let override_val = "SEEDmeFlagsOverride-7b2a";

    let mut overrides = BTreeMap::new();
    overrides.insert("cloud_backend".into(), json!(override_val));

    // The capture server answers `200 {}`, which fails MeFlagsResponse decoding after the request
    // is sent; verify each returned error also never echoes the bearer.
    for err in [
        runtime.block_on(fetch_me_flags(&origin, bearer, Some(team))).unwrap_err(),
        runtime.block_on(patch_me_flags(&origin, bearer, Some(team), &overrides)).unwrap_err(),
        runtime.block_on(reset_me_flags(&origin, bearer, None)).unwrap_err(),
    ] {
        assert!(!err.message.contains(bearer), "error echoed bearer: {err:?}");
    }

    let sent: Vec<_> =
        capture::requests_to(HOST).into_iter().filter(|r| r.target == "/v1/me/flags").collect();
    assert_eq!(sent.len(), 3, "{sent:?}");

    let bearer_places = capture::leaks(bearer);
    assert_eq!(bearer_places.len(), 3, "{bearer_places:?}");
    assert!(
        bearer_places.iter().all(|p| p.ends_with(": header authorization")),
        "{bearer_places:?}"
    );

    let team_places = capture::leaks(team);
    assert_eq!(team_places.len(), 2, "{team_places:?}");
    assert!(team_places.iter().all(|p| p.ends_with(": header x-cmux-team")), "{team_places:?}");

    let override_places = capture::leaks(override_val);
    assert_eq!(override_places.len(), 1, "{override_places:?}");
    assert!(override_places[0].ends_with(": body"), "{override_places:?}");

    let delete_req = sent.iter().find(|r| r.method == "DELETE").expect("DELETE request");
    assert!(
        delete_req.headers.iter().all(|(n, _)| !n.eq_ignore_ascii_case("x-cmux-team")),
        "DELETE without team must not send x-cmux-team: {delete_req:?}"
    );

    for req in &sent {
        assert!(!req.target.contains('?'), "no query: {}", req.target);
        let names: Vec<&str> = req.headers.iter().map(|(n, _)| n.as_str()).collect();
        for name in &names {
            assert!(
                [
                    "authorization",
                    "x-cmux-team",
                    "x-cmux-build-space",
                    "accept",
                    "content-type",
                    "content-length",
                    "user-agent",
                    "host",
                ]
                .iter()
                .any(|allowed| allowed.eq_ignore_ascii_case(name)),
                "{name} is not a header me_flags may send: {names:?}"
            );
        }
    }
}
