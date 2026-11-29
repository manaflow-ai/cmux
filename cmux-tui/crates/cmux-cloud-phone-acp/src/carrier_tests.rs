use super::*;
use std::time::Duration;
use tokio::io::BufReader;

#[tokio::test]
async fn handshake_refuses_old_daemons_before_sending_mobile_commands() {
    for (caps, allowed) in [
        (json!([]), false),
        (json!([AGENT_SESSION_TABS]), false),
        (json!([CLOUD_MOBILE_CHAT]), true),
    ] {
        let replies = format!(
            "{}\n{}\n",
            json!({"id":"cloud-mobile-identify","ok":true,"data":{"capabilities":caps}}),
            json!({"id":"cloud-mobile-host","ok":true})
        );
        let mut read = std::io::Cursor::new(replies.into_bytes());
        let mut write = Vec::new();
        assert_eq!(handshake(&mut read, &mut write).await.is_ok(), allowed);
        let commands: Vec<Value> = String::from_utf8(write)
            .unwrap()
            .lines()
            .map(|line| serde_json::from_str(line).unwrap())
            .collect();
        assert_eq!(commands[0]["cmd"], "identify");
        assert_eq!(commands.len(), if allowed { 2 } else { 1 });
        if allowed {
            assert_eq!(commands[1]["capabilities"][0], CLOUD_MOBILE_CHAT);
        }
    }
}

#[tokio::test]
async fn read_line_keeps_partial_data_when_cancelled() {
    let (mut writer, reader) = tokio::io::duplex(64);
    writer.write_all(b"{\"id\":1").await.unwrap();
    let mut reader = BufReader::new(reader);
    let mut partial = Vec::new();
    assert!(
        tokio::time::timeout(Duration::from_millis(5), read_line(&mut reader, &mut partial))
            .await
            .is_err()
    );
    assert_eq!(partial, br#"{"id":1"#);
    writer.write_all(b"}\n").await.unwrap();
    assert_eq!(read_line(&mut reader, &mut partial).await.unwrap(), br#"{"id":1}"#);
}

#[tokio::test]
async fn read_line_rejects_oversize_before_newline() {
    let (mut writer, reader) = tokio::io::duplex(MAX_NATIVE_LINE + 16);
    writer.write_all(&vec![b'x'; MAX_NATIVE_LINE + 1]).await.unwrap();
    let mut reader = BufReader::new(reader);
    let mut partial = Vec::new();
    assert_eq!(read_line(&mut reader, &mut partial).await.unwrap_err().code, "bad_request");
}
