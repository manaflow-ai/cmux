use super::*;
use crate::harness_health::Auth;
use serde_json::json;
use std::io::{BufRead, BufReader, Write};

#[test]
fn only_visible_rows_and_stable_release_tags_supply_evidence() {
    assert!(catalog_url("0.171.0").is_some());
    assert!(catalog_url("0.171.0/other").is_none());
    let rows = json!({"models":[{"slug":"public","visibility":"list"},{"slug":"private","visibility":"hide"}]});
    assert_eq!(visible(&rows).unwrap().into_keys().collect::<Vec<_>>(), ["public"]);
    assert!(visible(&json!({"models":[]})).is_none());
}

#[tokio::test]
async fn fill_from_populates_native_and_standalone_codex_cli_but_skips_unrelated_standalone() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let old_body =
        json!({"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list"}]})
            .to_string();
    let new_body = json!({"models":[
        {"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list"},
        {"slug":"gpt-6.3-astra","display_name":"GPT-6.3-Astra","visibility":"list"},
        {"slug":"gpt-hidden","display_name":"Hidden","visibility":"hide"}
    ]})
    .to_string();
    std::thread::spawn(move || {
        for stream in listener.incoming().take(4) {
            let Ok(mut stream) = stream else { continue };
            let mut line = String::new();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            if reader.read_line(&mut line).is_err() {
                continue;
            }
            let path = line.split_whitespace().nth(1).unwrap_or("");
            let (status, body) = if path.contains("rust-v0.171.0") {
                ("200 OK", old_body.as_str())
            } else if path.contains("rust-v0.177.3") {
                ("200 OK", new_body.as_str())
            } else {
                ("404 Not Found", "{}")
            };
            let _ = write!(
                stream,
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
        }
    });

    let mk = |id: &str, channel: Channel, package: Option<&str>| HarnessHealth {
        id: id.into(),
        program: id.into(),
        path: None,
        channel,
        package: package.map(str::to_owned),
        version: Some("0.171.0".into()),
        latest: Some("0.177.3".into()),
        latest_checked_at: Some(1),
        outdated: true,
        new_codex_models: None,
        auth: Auth::SignedIn,
        auth_detail: None,
        login: None,
        update: None,
        problem: None,
        checked_at: 1,
        auto_update: false,
        last_auto_update: None,
        codex_bundle: None,
    };

    let mut rows = vec![
        mk("codex-native", Channel::Native, Some("@openai/codex")),
        mk("codex-wrapper", Channel::Standalone, None),
        mk("codex-acp", Channel::Standalone, None),
    ];
    let codex_cli_ids = HashSet::from(["codex-native".to_owned(), "codex-wrapper".to_owned()]);
    fill_from(&mut rows, &[], &codex_cli_ids, &format!("http://127.0.0.1:{port}")).await;

    let expected = Some(BTreeMap::from([("gpt-6.3-astra".to_owned(), "GPT-6.3-Astra".to_owned())]));
    assert_eq!(rows[0].new_codex_models, expected, "native codex gets diff");
    assert_eq!(rows[1].new_codex_models, expected, "standalone codex wrapper gets diff");
    assert_eq!(rows[2].new_codex_models, None, "non-codex-cli standalone adapter is skipped");
}
