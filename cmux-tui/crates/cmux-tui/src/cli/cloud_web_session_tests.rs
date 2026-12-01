use super::*;
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

const PROJECT: &str = "p1";

fn answer(input: &[u8]) -> Value {
    let _ = rustls::crypto::ring::default_provider().install_default();
    tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(run(input))
}

/// A fake cmux platform: `POST /v1/web-session` answers `session` (status, body); it keeps every
/// request it saw.
fn platform(session: (u16, String)) -> (String, Arc<Mutex<Vec<String>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let origin = format!("http://{}", listener.local_addr().unwrap());
    let seen = Arc::new(Mutex::new(Vec::new()));
    let log = Arc::clone(&seen);
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut buffer = Vec::new();
            let mut chunk = [0_u8; 8192];
            loop {
                let n = stream.read(&mut chunk).unwrap_or(0);
                buffer.extend_from_slice(&chunk[..n]);
                let text = String::from_utf8_lossy(&buffer).to_string();
                if let Some(end) = text.find("\r\n\r\n") {
                    let length = text[..end]
                        .lines()
                        .find_map(|l| {
                            l.to_ascii_lowercase()
                                .strip_prefix("content-length: ")
                                .map(|v| v.trim().parse::<usize>().unwrap())
                        })
                        .unwrap_or(0);
                    if buffer.len() >= end + 4 + length {
                        break;
                    }
                }
                if n == 0 {
                    break;
                }
            }
            let request = String::from_utf8_lossy(&buffer).to_string();
            log.lock().unwrap().push(request.clone());
            let (status, body) = if request.starts_with("POST /v1/web-session ") {
                (session.0, session.1.as_str())
            } else {
                (404, "{}")
            };
            let reply = format!(
                "HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(reply.as_bytes());
        }
    });
    (origin, seen)
}

const WEB: &str = "https://cmux.example";

fn input(platform: &str, cookie_names: &[&str]) -> Vec<u8> {
    serde_json::to_vec(&json!({
        "authWebOrigin": WEB, "platformOrigin": platform, "url": format!("{WEB}/dashboard/billing?team=t1"),
        "signedIn": true, "stackProjectId": PROJECT, "bundleId": "com.cmuxterm.app.nightly",
        "cookieNames": cookie_names, "accessToken": "app-access", "refreshToken": "app-refresh"
    }))
    .unwrap()
}

fn session() -> String {
    json!({
        "after": "/dashboard/billing?team=t1", "expires_at": "2026-12-08T00:00:00.000Z",
        "cookies": [
            {"name": "hexclave-access", "value": "%5B%22web-refresh%22%2C%22web-access%22%5D", "path": "/",
             "secure": true, "http_only": false, "same_site": "lax", "max_age": 86_400},
            {"name": "__Host-hexclave-refresh-p1--default", "value": "%7B%22refresh_token%22%3A%22web-refresh%22%7D",
             "path": "/", "secure": true, "http_only": false, "same_site": "lax", "max_age": 604_800}
        ]
    })
    .to_string()
}

// The walkthrough's bug: the web asked a person who had just signed in to the app to sign in again.
#[test]
fn a_signed_in_app_hands_the_browser_its_own_new_session() {
    let (origin, seen) = platform((200, session()));
    let got = answer(&input(&origin, &[]));
    assert_eq!(got["kind"], "cookies", "{got}");
    assert_eq!(got["after"], "/dashboard/billing?team=t1");
    let cookies = got["cookies"].as_array().unwrap();
    let names: Vec<&str> = cookies.iter().map(|c| c["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["hexclave-access", "__Host-hexclave-refresh-p1--default"]);
    // As the app's decoder reads a cookie: host-only, with its end as seconds since 1970.
    assert_eq!(cookies[1]["value"], "%7B%22refresh_token%22%3A%22web-refresh%22%7D");
    assert_eq!(cookies[1]["domain"], Value::Null);
    assert_eq!((&cookies[1]["path"], &cookies[1]["secure"]), (&json!("/"), &json!(true)));
    assert_eq!((&cookies[1]["httpOnly"], &cookies[1]["sameSite"]), (&json!(false), &json!("lax")));
    assert!(cookies[1]["expiresAt"].as_u64().unwrap() > 1_700_000_000);

    let seen = seen.lock().unwrap();
    // One call: the app's whole session (bearer and refresh token) and the page, to the platform only.
    assert_eq!(seen.len(), 1);
    let call = &seen[0];
    let lower = call.to_ascii_lowercase();
    assert!(call.starts_with("POST /v1/web-session "), "{call}");
    assert!(
        lower.contains("authorization: bearer app-access")
            && lower.contains("x-stack-refresh-token: app-refresh")
            && lower.contains("content-type: application/json"),
        "{call}"
    );
    assert!(
        call.ends_with(r#"{"url":"https://cmux.example/dashboard/billing?team=t1"}"#),
        "{call}"
    );
    // The answer the app reads never carries the app's own tokens.
    assert!(!got.to_string().contains("app-access") && !got.to_string().contains("app-refresh"));
}

#[test]
fn a_profile_already_signed_in_a_signed_out_app_or_another_site_calls_nothing() {
    let (origin, seen) = platform((200, session()));
    let got = answer(&input(&origin, &["__Host-hexclave-refresh-p1--default"]));
    assert_eq!(got, json!({"kind": "plain", "reason": "alreadySignedIn"}));
    let mut signed_out: Value = serde_json::from_slice(&input(&origin, &[])).unwrap();
    signed_out["refreshToken"] = json!("");
    let got = answer(&serde_json::to_vec(&signed_out).unwrap());
    assert_eq!(got, json!({"kind": "plain", "reason": "signedOut"}));
    let mut elsewhere: Value = serde_json::from_slice(&input(&origin, &[])).unwrap();
    elsewhere["url"] = json!("https://cmux.example.evil.example/dashboard");
    let got = answer(&serde_json::to_vec(&elsewhere).unwrap());
    assert_eq!(got, json!({"kind": "plain", "reason": "otherSite"}));
    assert!(seen.lock().unwrap().is_empty());
}

#[test]
fn a_refusal_or_an_answer_without_the_session_opens_the_page_as_it_is() {
    // Off here (404), not this person's session (401), a page that is not ours (400), over budget (429),
    // the sign-in service down (503): every refusal's body is ignored.
    for status in [400, 401, 404, 429, 503] {
        let (origin, _) = platform((status, session()));
        assert_eq!(
            answer(&input(&origin, &[])),
            json!({"kind": "failed", "step": "session", "status": status})
        );
    }
    // A 200 that does not hold this build's session.
    for body in
        [r#"{"cookies":[]}"#.to_owned(), "<html>".to_owned(), session().replace("-p1--", "-p2--")]
    {
        let (origin, _) = platform((200, body));
        assert_eq!(
            answer(&input(&origin, &[])),
            json!({"kind": "failed", "step": "session", "status": 200})
        );
    }
    // Nothing listening.
    let closed = {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        format!("http://{}", listener.local_addr().unwrap())
    };
    assert_eq!(answer(&input(&closed, &[])), json!({"kind": "failed", "step": "session"}));
    assert_eq!(answer(b"not json"), json!({"kind": "failed", "step": "invalid"}));
}

// With no platform named, the deployment whose sign-in web origin it is serves the page.
#[test]
fn each_deployment_s_site_asks_its_own_platform() {
    if cmux_cloud_client::backend::platform_origin_env().is_some() {
        return;
    }
    for deployment in [PRODUCTION_DEPLOYMENT, STAGING_DEPLOYMENT, LOCAL_DEPLOYMENT] {
        let web = deployment.auth_web_origin;
        assert_eq!(platform_of(web).as_deref(), Some(deployment.platform_origin), "{web}");
        assert_eq!(
            platform_of(&format!("{web}/")).as_deref(),
            Some(deployment.platform_origin),
            "{web}/"
        );
    }
    // Development's site is staging's, so its pages get staging's platform.
    assert_eq!(
        platform_of(cmux_cloud_environment::DEVELOPMENT_DEPLOYMENT.auth_web_origin).as_deref(),
        Some(STAGING_DEPLOYMENT.platform_origin)
    );
    assert_eq!(platform_of("https://cmux.com.evil.example"), None);
    // A build with no platform for its site opens the page as it is, and its tokens go nowhere.
    let mut unknown: Value = serde_json::from_slice(&input("", &[])).unwrap();
    unknown["authWebOrigin"] = json!("https://web.unknown.example");
    unknown["url"] = json!("https://web.unknown.example/dashboard");
    assert_eq!(
        answer(&serde_json::to_vec(&unknown).unwrap()),
        json!({"kind": "plain", "reason": "noPlatform"})
    );
}
