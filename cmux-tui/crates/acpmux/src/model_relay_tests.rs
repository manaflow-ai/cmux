use super::*;

fn no_env(_: &str) -> Option<String> {
    None
}

#[test]
fn a_target_is_its_provider_and_path_without_any_key() {
    assert_eq!(
        split_target("/gemini/v1beta/models/g:streamGenerateContent?alt=sse&key=abc"),
        Some((Provider::Gemini, "/v1beta/models/g:streamGenerateContent?alt=sse".to_owned()))
    );
    assert_eq!(split_target("/gemini/v1beta/models?key=abc"), Some((Provider::Gemini, "/v1beta/models".to_owned())));
    assert_eq!(split_target("/gemini"), Some((Provider::Gemini, "/".to_owned())));
    // Only Gemini is relayed: Claude and Codex keep their own paths.
    assert_eq!(split_target("/claude/v1/messages"), None);
    assert_eq!(split_target("/codex/responses"), None);
    assert_eq!(split_target("http://example.com/gemini/x"), None);
}

#[tokio::test]
async fn a_request_keeps_its_body_and_loses_every_credential_the_caller_sent() {
    let body = br#"{"contents":[]}"#;
    let text = format!(
        "POST /gemini/v1beta/models/g:generateContent?key=caller HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\
         X-Goog-Api-Key: caller\r\nAuthorization: Bearer caller\r\nCookie: a=b\r\n\
         Content-Type: application/json\r\nContent-Length: {}\r\n\r\n",
        body.len()
    );
    let mut wire = text.into_bytes();
    wire.extend_from_slice(body);
    let request = read_request(&mut wire.as_slice()).await.unwrap();
    assert_eq!(request.provider, Provider::Gemini);
    assert_eq!(request.method, "POST");
    assert_eq!(request.target, "/v1beta/models/g:generateContent");
    assert_eq!(request.headers, vec![("content-type".to_owned(), "application/json".to_owned())]);
    assert_eq!(request.body, body);
}

#[tokio::test]
async fn a_request_for_a_provider_that_is_not_relayed_is_refused() {
    let wire = b"POST /claude/v1/messages HTTP/1.1\r\ncontent-length: 0\r\n\r\n".to_vec();
    let failure = read_request(&mut wire.as_slice()).await.unwrap_err();
    assert_eq!((failure.status, failure.reason), (404, "relay.unknown_provider"));
}

#[tokio::test]
async fn the_home_machines_credential_is_its_own_key_then_its_saved_sign_in() {
    let home = tempfile::tempdir().unwrap();
    let none = credential(Provider::Gemini, home.path(), &no_env, 1).await.unwrap_err();
    assert_eq!((none.status, none.reason), (401, "relay.home_not_signed_in"));

    std::fs::create_dir_all(home.path().join(".gemini")).unwrap();
    std::fs::write(
        home.path().join(".gemini/oauth_creds.json"),
        r#"{"access_token":"stand-in-sign-in","expiry_date":2000}"#,
    )
    .unwrap();
    let signed_in = credential(Provider::Gemini, home.path(), &no_env, 1000).await.unwrap();
    assert_eq!((signed_in.header, signed_in.value.as_str(), signed_in.source), ("authorization", "Bearer stand-in-sign-in", "sign-in"));
    // Its value is in no debug output.
    assert!(!format!("{signed_in:?}").contains("stand-in-sign-in"));

    let expired = credential(Provider::Gemini, home.path(), &no_env, 2000).await.unwrap_err();
    assert_eq!(expired.reason, "relay.home_sign_in_expired");
    assert!(!expired.message.contains("stand-in-sign-in"));

    // A key of the person's own on the home machine wins; a placeholder is no key.
    std::fs::write(home.path().join(".gemini/.env"), "export GEMINI_API_KEY=\"stand-in-key\"\n").unwrap();
    let keyed = credential(Provider::Gemini, home.path(), &no_env, 1000).await.unwrap();
    assert_eq!((keyed.header, keyed.value.as_str(), keyed.source), ("x-goog-api-key", "stand-in-key", "dotenv"));
    let placeholder = |name: &str| (name == "GEMINI_API_KEY").then(|| PLACEHOLDER_KEY.to_owned());
    let still = credential(Provider::Gemini, home.path(), &placeholder, 1000).await.unwrap();
    assert_eq!(still.source, "dotenv");
}

#[test]
fn the_upstream_is_the_home_machines_own_base_url_else_googles() {
    assert_eq!(upstream(Provider::Gemini, &no_env), "https://generativelanguage.googleapis.com");
    let set = |name: &str| (name == "GOOGLE_GEMINI_BASE_URL").then(|| "http://127.0.0.1:9/".to_owned());
    assert_eq!(upstream(Provider::Gemini, &set), "http://127.0.0.1:9");
    let odd = |name: &str| (name == "GOOGLE_GEMINI_BASE_URL").then(|| "file:///etc".to_owned());
    assert_eq!(upstream(Provider::Gemini, &odd), "https://generativelanguage.googleapis.com");
}

#[test]
fn a_failure_is_one_whole_http_answer_with_its_reason() {
    let text = String::from_utf8(Failure::new(503, "relay.home_unreachable", "start it").response()).unwrap();
    assert!(text.starts_with("HTTP/1.1 503 "), "{text}");
    assert!(text.contains("connection: close"), "{text}");
    let body: serde_json::Value = serde_json::from_str(text.split("\r\n\r\n").nth(1).unwrap()).unwrap();
    assert_eq!(body["error"]["message"], "start it");
    assert_eq!(body["error"]["details"][0]["reason"], "relay.home_unreachable");
}
