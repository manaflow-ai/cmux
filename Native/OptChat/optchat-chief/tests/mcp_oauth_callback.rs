//! The MCP sign-in's loopback callback at its HTTP boundary: a browser tab that comes back from
//! Linear, Sentry or any server ends on a page served by the loopback itself (no hop to a
//! website, so no local-network prompt), that page names the app and the outcome, never
//! reflects the query unescaped, and carries the no-referrer, CSP, no-frame and noindex headers.
//! A forged state is refused and the sign-in keeps waiting; a finished one closes the listener.

use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc;
use std::thread;

use cmux_mcp_connect::discovery::AuthServer;
use optchat_chief::mcp_hub::oauth::{self, Pending, Started};
use optchat_chief::mcp_hub::store::OAuthTokens;

/// A one-shot fake endpoint: answers each of `answers` in turn with `(status, json)`, and sends
/// each request body it read on the channel.
fn fake_endpoint(answers: Vec<(u16, &'static str)>) -> (String, mpsc::Receiver<String>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let url = format!("http://{}/endpoint", listener.local_addr().unwrap());
    let (tx, rx) = mpsc::channel();
    thread::spawn(move || {
        for (status, json) in answers {
            let (conn, _) = listener.accept().unwrap();
            let mut reader = BufReader::new(conn);
            let mut len = 0usize;
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                if let Some(v) = line.to_ascii_lowercase().strip_prefix("content-length:") {
                    len = v.trim().parse().unwrap();
                }
                if line == "\r\n" || line.is_empty() {
                    break;
                }
            }
            let mut body = vec![0; len];
            reader.read_exact(&mut body).unwrap();
            let _ = tx.send(String::from_utf8(body).unwrap());
            let mut conn = reader.into_inner();
            let _ = write!(
                conn,
                "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{json}",
                json.len()
            );
        }
    });
    (url, rx)
}

/// A sign-in waiting on its loopback, as `oauth::start` leaves it, with `token_endpoint`.
fn started(app: Option<&str>, token_endpoint: &str) -> (Started, u16) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let auth = AuthServer::parse(
        &serde_json::json!({
            "issuer": "https://auth.example.com",
            "authorization_endpoint": "https://auth.example.com/authorize",
            "token_endpoint": token_endpoint,
            "revocation_endpoint": "https://auth.example.com/revoke",
            "code_challenge_methods_supported": ["S256"],
        })
        .to_string(),
    )
    .unwrap();
    let started = Started {
        authorize_url: "https://auth.example.com/authorize".into(),
        listener,
        pending: Pending {
            auth,
            state: "the-state".into(),
            verifier: "the-verifier".into(),
            redirect_uri: format!("http://127.0.0.1:{port}/callback"),
            client_id: "client".into(),
            resource: "https://mcp.example.com/mcp".into(),
            app: app.map(str::to_owned),
        },
    };
    (started, port)
}

/// The browser's request for `path` on the loopback: (status line, headers, body).
fn get(port: u16, path: &str) -> (String, String, String) {
    let mut conn = TcpStream::connect(("127.0.0.1", port)).unwrap();
    write!(
        conn,
        "GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n"
    )
    .unwrap();
    let mut text = String::new();
    conn.read_to_string(&mut text).unwrap();
    let (head, body) = text.split_once("\r\n\r\n").unwrap();
    let (status, headers) = head.split_once("\r\n").unwrap();
    (status.to_owned(), headers.to_owned(), body.to_owned())
}

fn assert_safe_headers(headers: &str, body: &str) {
    for h in [
        "Cache-Control: no-store",
        "Referrer-Policy: no-referrer",
        "X-Frame-Options: DENY",
        "X-Content-Type-Options: nosniff",
        "X-Robots-Tag: noindex",
        "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'",
        &format!("Content-Length: {}", body.len()),
    ] {
        assert!(headers.contains(h), "missing {h} in {headers}");
    }
    // The page stays on the loopback: no redirect, no script, nothing fetched from a website.
    assert!(!headers.contains("Location:"), "{headers}");
    assert!(
        !body.contains("<script") && !body.contains("http"),
        "{body}"
    );
}

#[test]
fn linear_ends_on_a_local_connected_page_after_a_forged_state_is_refused() {
    let (token_url, _) = fake_endpoint(vec![(
        200,
        r#"{"access_token":"at","refresh_token":"rt","expires_in":3600}"#,
    )]);
    let (started, port) = started(Some("Linear"), &token_url);
    let waiting = thread::spawn(move || oauth::wait(started));

    let (status, headers, body) = get(port, "/callback?code=stolen&state=forged");
    assert_eq!(status, "HTTP/1.1 400 Bad Request");
    assert_safe_headers(&headers, &body);
    assert!(
        body.contains("<h1>Not connected</h1>") && !body.contains("Linear"),
        "{body}"
    );

    let (status, headers, body) = get(port, "/callback?code=secret-code&state=the-state");
    assert_eq!(status, "HTTP/1.1 200 OK");
    assert_safe_headers(&headers, &body);
    assert!(body.contains("<h1>Linear connected</h1>"), "{body}");
    assert!(body.contains("You can close this tab"), "{body}");
    assert!(
        !body.contains("secret-code") && !body.contains("the-state"),
        "{body}"
    );

    let tokens = waiting.join().unwrap().unwrap();
    assert_eq!(tokens.access_token, "at");
    assert_eq!(
        tokens.revocation_endpoint.as_deref(),
        Some("https://auth.example.com/revoke")
    );
    // A replayed callback finds no listener (the sign-in is single use); should another test
    // have taken the port since, it is not this sign-in's page that answers.
    if let Ok(mut conn) = TcpStream::connect(("127.0.0.1", port)) {
        let _ = write!(
            conn,
            "GET /callback?code=secret-code&state=the-state HTTP/1.1\r\n\r\n"
        );
        let mut text = String::new();
        let _ = conn.read_to_string(&mut text);
        assert!(!text.contains("Linear connected"), "{text}");
    }
}

#[test]
fn a_provider_error_that_mentions_state_ends_the_sign_in_at_once() {
    let (started, port) = started(Some("Linear"), "http://127.0.0.1:9/unused");
    let waiting = thread::spawn(move || oauth::wait(started));
    let (status, _, body) = get(port, "/callback?state=the-state&error=invalid_state");
    assert_eq!(status, "HTTP/1.1 400 Bad Request");
    assert!(body.contains("<h1>Linear was not connected</h1>"), "{body}");
    assert!(waiting.join().unwrap().is_err());
}

#[test]
fn refreshed_and_older_saved_tokens_keep_a_way_to_be_revoked() {
    let (token_url, _) = fake_endpoint(vec![(200, r#"{"access_token":"new"}"#)]);
    let old = OAuthTokens {
        access_token: "old".into(),
        refresh_token: Some("rt".into()),
        token_endpoint: token_url,
        revocation_endpoint: Some("https://auth.example.com/revoke".into()),
        ..OAuthTokens::default()
    };
    let fresh = oauth::refresh(&old).unwrap();
    assert_eq!(fresh.access_token, "new");
    assert_eq!(fresh.revocation_endpoint, old.revocation_endpoint);
    // A tokens file saved before the field existed still loads, and writes back without it.
    let saved = r#"{"access_token":"a","client_id":"c","token_endpoint":"t","resource":"r"}"#;
    let loaded: OAuthTokens = serde_json::from_str(saved).unwrap();
    assert!(loaded.revocation_endpoint.is_none());
    assert!(
        !serde_json::to_string(&loaded)
            .unwrap()
            .contains("revocation")
    );
}

#[test]
fn a_refused_sentry_sign_in_says_so_and_escapes_the_server_error() {
    let (started, port) = started(Some("Sentry"), "http://127.0.0.1:9/unused");
    let waiting = thread::spawn(move || oauth::wait(started));
    let (status, headers, body) = get(
        port,
        "/callback?state=the-state&error=%3Cscript%3Ealert(1)%3C%2Fscript%3E%22%27",
    );
    assert_eq!(status, "HTTP/1.1 400 Bad Request");
    assert_safe_headers(&headers, &body);
    assert!(body.contains("<h1>Sentry was not connected</h1>"), "{body}");
    assert!(
        body.contains("&lt;script&gt;alert(1)&lt;/script&gt;&quot;&#39;"),
        "{body}"
    );
    assert!(waiting.join().unwrap().is_err());
}

#[test]
fn a_failed_token_swap_shows_an_error_page_not_a_connected_one() {
    let (token_url, _) = fake_endpoint(vec![(400, r#"{"error":"invalid_grant"}"#)]);
    let (started, port) = started(Some("Linear"), &token_url);
    let waiting = thread::spawn(move || oauth::wait(started));
    let (status, headers, body) = get(port, "/callback?code=c&state=the-state");
    assert_eq!(status, "HTTP/1.1 400 Bad Request");
    assert_safe_headers(&headers, &body);
    assert!(body.contains("<h1>Linear was not connected</h1>"), "{body}");
    assert!(waiting.join().unwrap().is_err());
}

#[test]
fn a_server_off_the_registry_gets_the_generic_page() {
    let (token_url, _) = fake_endpoint(vec![(200, r#"{"access_token":"at"}"#)]);
    let (started, port) = started(None, &token_url);
    let waiting = thread::spawn(move || oauth::wait(started));
    let (_, _, body) = get(port, "/favicon.ico");
    assert!(body.is_empty());
    let (status, _, body) = get(port, "/callback?code=c&state=the-state");
    assert_eq!(status, "HTTP/1.1 200 OK");
    assert!(body.contains("<h1>Connected</h1>"), "{body}");
    assert!(waiting.join().unwrap().is_ok());
}

#[test]
fn removing_a_server_revokes_its_refresh_and_access_tokens() {
    let (url, bodies) = fake_endpoint(vec![(200, "{}"), (200, "{}")]);
    let tokens = OAuthTokens {
        access_token: "at".into(),
        refresh_token: Some("rt".into()),
        client_id: "client".into(),
        revocation_endpoint: Some(url),
        ..OAuthTokens::default()
    };
    oauth::revoke(&tokens).unwrap();
    assert_eq!(
        bodies.recv().unwrap(),
        "token=rt&token_type_hint=refresh_token&client_id=client"
    );
    assert_eq!(
        bodies.recv().unwrap(),
        "token=at&token_type_hint=access_token&client_id=client"
    );
    let none = OAuthTokens::default();
    assert!(oauth::revoke(&none).is_err());
}
