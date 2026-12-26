use super::*;
use serde_json::json;
use std::net::TcpListener;
use std::sync::{Arc, Mutex};

/// A fake platform that answers every request with `reply` and keeps what it saw.
fn owner(status: u16, reply: &'static str) -> (String, Arc<Mutex<Vec<String>>>) {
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
            log.lock().unwrap().push(String::from_utf8_lossy(&buffer).to_string());
            let _ = stream.write_all(
                format!("HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{reply}", reply.len())
                    .as_bytes(),
            );
        }
    });
    (origin, seen)
}

fn run(input: Value) -> Value {
    let _ = rustls::crypto::ring::default_provider().install_default();
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap()
        .block_on(relay(input.to_string().as_bytes()))
}

const STAFF: &str = r#"{"effective":{"cloud_backend":"v3"},"staff_eligible":true,"personal_overrides":{"cloud_backend":"v3"},"definitions":[{"key":"cloud_backend","type":"enum","allowedValues":["v1","v3"],"defaultValue":"v1","staffOverridable":true}],"sources":{"cloud_backend":"personal_override"}}"#;

/// The JSON body of a kept request.
fn body(request: &str) -> Value {
    serde_json::from_str(request.split("\r\n\r\n").nth(1).unwrap()).unwrap()
}

#[test]
fn each_op_is_its_own_call_with_the_bearer_and_team() {
    let (api, seen) = owner(200, STAFF);
    let send = |request: Value| {
        run(json!({"api": api, "credential": "tok", "team": "team_x", "request": request}))
    };
    let listed = send(json!({"op": "list"}));
    assert_eq!(listed["ok"], true);
    assert_eq!(listed["value"]["staff_eligible"], true);
    assert_eq!(listed["value"]["personal_overrides"], json!({"cloud_backend": "v3"}));
    assert_eq!(listed["value"]["definitions"][0]["allowedValues"], json!(["v1", "v3"]));
    assert_eq!(listed["value"]["definitions"][0]["defaultValue"], "v1");
    assert_eq!(send(json!({"op": "set", "overrides": {"cloud_backend": "v3"}}))["ok"], true);
    assert_eq!(send(json!({"op": "set", "overrides": {"cloud_backend": null}}))["ok"], true);
    assert_eq!(send(json!({"op": "reset"}))["ok"], true);

    let seen = seen.lock().unwrap();
    let calls: Vec<&str> = seen.iter().map(|r| r.split(" HTTP/").next().unwrap()).collect();
    assert_eq!(
        calls,
        ["GET /v1/me/flags", "PATCH /v1/me/flags", "PATCH /v1/me/flags", "DELETE /v1/me/flags"]
    );
    assert_eq!(body(&seen[1]), json!({"overrides": {"cloud_backend": "v3"}}));
    assert_eq!(body(&seen[2]), json!({"overrides": {"cloud_backend": null}}));
    for request in seen.iter() {
        let lower = request.to_ascii_lowercase();
        assert!(lower.contains("authorization: bearer tok"), "{request}");
        assert!(lower.contains("x-cmux-team: team_x"), "{request}");
    }
}

#[test]
fn a_refusal_keeps_its_status_and_words_and_never_the_token() {
    let (api, _) = owner(403, r#"{"code":"flags.staff_required","message":"staff only"}"#);
    assert_eq!(
        run(json!({"api": api, "credential": "tok", "request": {"op": "reset"}})),
        refusal("flags.staff_required", "staff only", 403)
    );
    let (api, _) = owner(400, r#"{"code":"flags.invalid","message":"bad token secret_tok_999"}"#);
    let answer =
        run(json!({"api": api, "credential": "secret_tok_999", "request": {"op": "list"}}));
    assert_eq!(answer["error"]["status"], 400);
    assert!(!answer.to_string().contains("secret_tok_999"), "{answer}");
}

#[test]
fn nothing_is_sent_signed_out_or_for_a_bad_request() {
    let (api, seen) = owner(200, STAFF);
    let signed_out = run(json!({"api": api, "credential": " ", "request": {"op": "list"}}));
    assert_eq!(signed_out["error"]["code"], "not_signed_in");
    for request in [json!({"op": "delete"}), json!({"op": "set"}), json!(null)] {
        let answer = run(json!({"api": api, "credential": "secret_tok_999", "request": request}));
        assert_eq!(answer["error"]["code"], "invalid_params");
        assert!(!answer.to_string().contains("secret_tok_999"), "{answer}");
    }
    assert!(seen.lock().unwrap().is_empty());
}

#[test]
fn an_unsafe_origin_is_refused() {
    for api in [
        "http://example.com",
        "https://api.example.com/prefix",
        "https://user:pw@api.example.com",
        "https://api.example.com?a=1",
    ] {
        let answer = run(json!({"api": api, "credential": "tok", "request": {"op": "list"}}));
        assert_eq!(answer["error"]["code"], "flags.invalid", "{api}");
    }
}
