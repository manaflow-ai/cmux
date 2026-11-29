use super::*;
use flate2::read::DeflateDecoder;
use std::io::Read as _;

fn session_list(rows: usize) -> String {
    let rows: Vec<Value> = (0..rows)
        .map(|i| {
            serde_json::json!({"sessionId": format!("s-{i}"), "name": format!("chat {i}"),
            "harness": "claude", "cwd": "/Users/me/work/project", "status": "idle",
            "preview": "The tests pass and the change is ready for review. ".repeat(3)})
        })
        .collect();
    serde_json::json!({"jsonrpc": "2.0", "id": 3, "result": {"sessions": rows}}).to_string()
}

#[test]
fn a_large_list_goes_as_an_envelope_the_phone_can_read() {
    let text = session_list(500);
    let bytes = envelope(&text).expect("a session list shrinks");
    assert_eq!(bytes[0], MARKER);
    let text_len = u32::from_be_bytes(bytes[1..5].try_into().unwrap()) as usize;
    let deflated = u32::from_be_bytes(bytes[5..9].try_into().unwrap()) as usize;
    assert_eq!(text_len, text.len());
    assert_eq!(deflated + 9, bytes.len());
    assert!(bytes.len() * 4 < text.len(), "{} of {}", bytes.len(), text.len());
    let mut back = String::new();
    DeflateDecoder::new(&bytes[9..]).read_to_string(&mut back).unwrap();
    assert_eq!(back, text);
}

#[tokio::test]
async fn small_messages_and_phones_that_did_not_ask_get_text() {
    let small = r#"{"jsonrpc":"2.0","id":1,"result":{}}"#;
    assert_eq!(&frame(true, small).await[..], small.as_bytes());
    let large = session_list(500);
    assert_eq!(&frame(false, &large).await[..], large.as_bytes());
    assert_eq!(frame(true, &large).await[0], MARKER);
}

#[test]
fn only_deflate_is_asked_for() {
    assert!(asked(&serde_json::json!({"compression": "deflate"})));
    assert!(!asked(&serde_json::json!({})));
    assert!(!asked(&serde_json::json!({"compression": "zlib"})));
    assert!(!asked(&Value::Null));
}
