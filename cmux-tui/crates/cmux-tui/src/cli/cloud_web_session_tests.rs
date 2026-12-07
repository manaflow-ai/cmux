use super::*;
use std::io::{Read, Write};
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

const PROJECT: &str = "p1";

fn answer(input: &[u8]) -> Value {
    let _ = rustls::crypto::ring::default_provider().install_default();
    tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap().block_on(run(input))
}

/// A fake cmux web: the mint route answers `mint`, the exchange route `exchange` (status, extra header
/// lines); it keeps every request it saw.
fn web(
    mint: (u16, &'static str),
    exchange: (u16, &'static str),
) -> (String, Arc<Mutex<Vec<String>>>) {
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
            let reply = if request.starts_with("POST /api/auth/session-handoff ") {
                format!(
                    "HTTP/1.1 {} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{}",
                    mint.0,
                    mint.1.len(),
                    mint.1
                )
            } else {
                format!(
                    "HTTP/1.1 {} X\r\n{}content-length: 0\r\nconnection: close\r\n\r\n",
                    exchange.0, exchange.1
                )
            };
            let _ = stream.write_all(reply.as_bytes());
        }
    });
    (origin, seen)
}

fn input(origin: &str, cookie_names: &[&str]) -> Vec<u8> {
    serde_json::to_vec(&json!({
        "authWebOrigin": origin, "url": format!("{origin}/dashboard/billing?team=t1"), "signedIn": true,
        "stackProjectId": PROJECT, "bundleId": "com.cmuxterm.app.nightly", "cookieNames": cookie_names,
        "accessToken": "app-access", "refreshToken": "app-refresh"
    }))
    .unwrap()
}

const MINTED: &str = r#"{"accessToken":"web-access","refreshToken":"web-refresh","expiresAt":"2026-12-08T00:00:00Z"}"#;
const READY: &str = "x-cmux-app-session-handoff: ready\r\nset-cookie: hexclave-access=%5B%5D; Path=/; Max-Age=86400; SameSite=lax\r\nset-cookie: hexclave-refresh-p1--default=%7B%7D; Path=/; Max-Age=2592000; SameSite=lax\r\n";

// The walkthrough's bug: the web asked a person who had just signed in to the app to sign in again.
#[test]
fn a_signed_in_app_hands_the_browser_its_own_new_session() {
    let (origin, seen) = web((200, MINTED), (204, READY));
    let got = answer(&input(&origin, &[]));
    assert_eq!(got["kind"], "cookies", "{got}");
    assert_eq!(got["after"], "/dashboard/billing?team=t1");
    let names: Vec<&str> =
        got["cookies"].as_array().unwrap().iter().map(|c| c["name"].as_str().unwrap()).collect();
    assert_eq!(names, ["hexclave-access", "hexclave-refresh-p1--default"]);

    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 2);
    // The mint carries the app's tokens and names the browser as its recipient.
    let mint = seen[0].to_ascii_lowercase();
    assert!(
        mint.contains("authorization: bearer app-access")
            && mint.contains("x-stack-refresh-token: app-refresh"),
        "{mint}"
    );
    assert!(
        seen[0].contains(r#""recipient":{"bundleId":"com.cmuxterm.app.nightly","tag":"web"}"#),
        "{}",
        seen[0]
    );
    // The exchange carries only the minted session, never the app's own tokens or a bearer.
    let exchange = &seen[1];
    let lower = exchange.to_ascii_lowercase();
    assert!(exchange.starts_with("POST /handler/app-session-handoff "), "{exchange}");
    assert!(
        lower.contains("x-cmux-app-session-handoff: 1")
            && lower.contains("x-cmux-app-session-response: cookies")
    );
    assert!(lower.contains("content-type: application/x-www-form-urlencoded"));
    assert!(exchange.ends_with("after=%2Fdashboard%2Fbilling%3Fteam%3Dt1&access_token=web-access&refresh_token=web-refresh"), "{exchange}");
    assert!(
        !lower.contains("authorization:")
            && !exchange.contains("app-access")
            && !exchange.contains("app-refresh")
    );
}

#[test]
fn a_profile_already_signed_in_or_a_signed_out_app_calls_nothing() {
    let (origin, seen) = web((200, MINTED), (204, READY));
    let got = answer(&input(&origin, &["hexclave-refresh-p1--default"]));
    assert_eq!(got, json!({"kind": "plain", "reason": "alreadySignedIn"}));
    let mut signed_out: Value = serde_json::from_slice(&input(&origin, &[])).unwrap();
    signed_out["refreshToken"] = json!("");
    let got = answer(&serde_json::to_vec(&signed_out).unwrap());
    assert_eq!(got, json!({"kind": "plain", "reason": "signedOut"}));
    assert!(seen.lock().unwrap().is_empty());
}

#[test]
fn a_failed_step_opens_the_page_as_it_is() {
    let (origin, _) = web((401, r#"{"error":"unauthorized"}"#), (204, READY));
    assert_eq!(
        answer(&input(&origin, &[])),
        json!({"kind": "failed", "step": "mint", "status": 401})
    );
    // A redirect to sign-in (the route's answer to a bad session), a rate limit, or a 204 without the session.
    for exchange in [
        (303, "location: /handler/sign-in\r\n"),
        (429, ""),
        (204, "x-cmux-app-session-handoff: ready\r\n"),
    ] {
        let (origin, _) = web((200, MINTED), exchange);
        assert_eq!(
            answer(&input(&origin, &[])),
            json!({"kind": "failed", "step": "exchange", "status": exchange.0})
        );
    }
    assert_eq!(answer(b"not json"), json!({"kind": "failed", "step": "invalid"}));
}
