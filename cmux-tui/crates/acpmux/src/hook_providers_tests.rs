use super::*;

use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

fn provider(url: &str) -> Provider {
    Provider {
        name: "guards".into(),
        url: url.into(),
        events: vec!["PreToolUse".into(), "Stop".into()],
        matcher: Some("Bash|Read".into()),
        timeout_s: 10,
        on_error: OnError::Allow,
        headers: BTreeMap::from([("X-Token".into(), "t-${HOOK_TOKEN}-${SECRET}".into())]),
        env: vec!["HOOK_TOKEN".into()],
        owns: Vec::new(),
    }
}

/// A one-shot-per-connection HTTP server answering each request with `status` and `body`,
/// after `delay`; it records every request's body and headers.
async fn server(
    status: u16,
    body: &'static str,
    delay: Duration,
) -> (String, Arc<std::sync::Mutex<Vec<String>>>, Arc<AtomicUsize>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/hook", listener.local_addr().unwrap());
    let seen = Arc::new(std::sync::Mutex::new(Vec::new()));
    let connections = Arc::new(AtomicUsize::new(0));
    let (seen2, conns2) = (seen.clone(), connections.clone());
    tokio::spawn(async move {
        loop {
            let Ok((mut sock, _)) = listener.accept().await else { return };
            conns2.fetch_add(1, Ordering::SeqCst);
            let seen = seen2.clone();
            tokio::spawn(async move {
                loop {
                    let mut buf = Vec::new();
                    let mut chunk = [0u8; 4096];
                    // Read headers, then the body by content-length.
                    let head_end = loop {
                        let Ok(n) = sock.read(&mut chunk).await else { return };
                        if n == 0 {
                            return;
                        }
                        buf.extend_from_slice(&chunk[..n]);
                        if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                            break i + 4;
                        }
                    };
                    let head = String::from_utf8_lossy(&buf[..head_end]).to_string();
                    let len = head
                        .lines()
                        .find_map(|l| {
                            l.to_ascii_lowercase()
                                .strip_prefix("content-length:")
                                .map(|v| v.trim().parse::<usize>().unwrap_or(0))
                        })
                        .unwrap_or(0);
                    while buf.len() < head_end + len {
                        let Ok(n) = sock.read(&mut chunk).await else { return };
                        if n == 0 {
                            return;
                        }
                        buf.extend_from_slice(&chunk[..n]);
                    }
                    seen.lock().unwrap().push(String::from_utf8_lossy(&buf).to_string());
                    tokio::time::sleep(delay).await;
                    let reply = format!(
                        "HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\n\r\n{body}",
                        body.len()
                    );
                    if sock.write_all(reply.as_bytes()).await.is_err() {
                        return;
                    }
                }
            });
        }
    });
    (url, seen, connections)
}

fn env() -> BTreeMap<String, String> {
    BTreeMap::from([("HOOK_TOKEN".into(), "abc".into()), ("SECRET".into(), "nope".into())])
}

#[test]
fn headers_expand_only_allowed_env() {
    let p = provider("http://x/");
    assert_eq!(p.request_headers(&env()), vec![("X-Token".into(), "t-abc-".into())]);
}

#[test]
fn invalid_registrations_say_why() {
    let mut p = provider("ftp://x/");
    assert!(p.invalid().unwrap().contains("url"));
    p.url = "http://x/".into();
    p.events = vec!["SessionStart".into()];
    assert!(p.invalid().unwrap().contains("event"));
    p.events = vec!["Stop".into()];
    p.name = "a/b".into();
    assert!(p.invalid().unwrap().contains("name"));
    p.name = "ok".into();
    p.matcher = Some("(".into());
    assert!(p.invalid().unwrap().contains("matcher"));
}

#[test]
fn registry_round_trips_private_and_skips_bad_files() {
    let home = tempfile::tempdir().unwrap();
    let p = provider("http://127.0.0.1:1/x");
    let path = save(home.path(), &p).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
    }
    std::fs::write(dir(home.path()).join("broken.json"), "{").unwrap();
    assert_eq!(load(home.path()), vec![p.clone()]);
    assert_eq!(find(home.path(), "guards"), Some(p));
    assert!(remove(home.path(), "guards").unwrap());
    assert!(!remove(home.path(), "guards").unwrap());
    assert!(load(home.path()).is_empty());
}

#[test]
fn initialize_gets_one_entry_per_event_and_deny_blocks_on_failure() {
    let mut request =
        json!({"subtype": "initialize", "hooks": {"PreToolUse": [{"hookCallbackIds": ["own"]}]}});
    let mut p = provider("http://x/");
    p.on_error = OnError::Deny;
    add_to_initialize(&mut request, &[p]);
    let pre = request["hooks"]["PreToolUse"].as_array().unwrap();
    assert_eq!(pre.len(), 2, "the daemon's own entries stay first");
    assert_eq!(pre[1]["hookCallbackIds"], json!(["acpmux-provider:guards"]));
    assert_eq!(pre[1]["matcher"], json!("Bash|Read"));
    assert_eq!(pre[1]["onFailure"], json!("block"));
    assert_eq!(pre[1]["timeout"], json!(10));
    assert_eq!(request["hooks"]["Stop"].as_array().unwrap().len(), 1);
}

#[tokio::test]
async fn answer_relays_the_providers_output_and_reuses_one_connection() {
    let (url, seen, connections) = server(
        200,
        r#"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"no"}}"#,
        Duration::ZERO,
    )
    .await;
    let p = provider(&url);
    let input = json!({"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": "ls"}});
    for _ in 0..5 {
        let out = answer(&p, &input, &env(), Duration::from_secs(5)).await;
        assert_eq!(out["hookSpecificOutput"]["permissionDecision"], json!("deny"));
    }
    let seen = seen.lock().unwrap();
    assert_eq!(seen.len(), 5);
    assert!(seen[0].to_ascii_lowercase().contains("x-token: t-abc-"));
    assert!(seen[0].contains(r#""tool_name":"Bash""#));
    assert_eq!(connections.load(Ordering::SeqCst), 1, "keep-alive: one connection for every call");
}

#[tokio::test]
async fn empty_body_is_no_decision() {
    let (url, _, _) = server(200, "", Duration::ZERO).await;
    let out = answer(
        &provider(&url),
        &json!({"hook_event_name": "Stop"}),
        &env(),
        Duration::from_secs(5),
    )
    .await;
    assert_eq!(out, json!({}));
}

#[tokio::test]
async fn failures_allow_or_deny_as_registered() {
    let (url500, _, _) = server(500, "boom", Duration::ZERO).await;
    let (slow, _, _) = server(200, "{}", Duration::from_secs(3)).await;
    let dead = "http://127.0.0.1:9/hook".to_string();
    let pre = json!({"hook_event_name": "PreToolUse", "tool_name": "Bash"});
    let stop = json!({"hook_event_name": "Stop"});
    for url in [&url500, &slow, &dead] {
        let mut p = provider(url);
        assert_eq!(answer(&p, &pre, &env(), Duration::from_millis(300)).await, json!({}), "{url}");
        p.on_error = OnError::Deny;
        let out = answer(&p, &pre, &env(), Duration::from_millis(300)).await;
        assert_eq!(out["hookSpecificOutput"]["permissionDecision"], json!("deny"), "{url}");
        let out = answer(&p, &stop, &env(), Duration::from_millis(300)).await;
        assert_eq!(out["decision"], json!("block"), "{url}");
    }
}
