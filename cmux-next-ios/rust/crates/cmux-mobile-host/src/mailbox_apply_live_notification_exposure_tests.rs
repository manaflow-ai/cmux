use super::*;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

#[tokio::test]
async fn live_notification_reply_cannot_type_into_a_blocked_agent() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("daemon.sock");
    let listener = tokio::net::UnixListener::bind(&path).unwrap();
    let backend = tokio::spawn(async move {
        let (socket, _) = listener.accept().await.unwrap();
        let (read, mut write) = socket.into_split();
        let mut lines = BufReader::new(read).lines();
        let mut commands = Vec::new();
        while let Some(line) = lines.next_line().await.unwrap() {
            let request: Value = serde_json::from_str(&line).unwrap();
            let cmd = request["cmd"].as_str().unwrap().to_owned();
            commands.push(cmd.clone());
            let data = match cmd.as_str() {
                "list-notifications" => {
                    json!({"notifications":[{"notification":12,"surface":7,"reply":true,
                    "created_at_ms":crate::mailbox::now()*1000,"poster_pid":5000,"poster_executable":"/usr/local/bin/claude"}]})
                }
                "process-info" => {
                    json!({"foreground_pid":5000,"foreground_executable":"/usr/local/bin/claude"})
                }
                "list-agents" => {
                    json!({"agents":[{"surface":7,"agent":"claude","state":"blocked","agent_session_id":"chat-off"}]})
                }
                "identify" => json!({"capabilities":[SEND_EXPECT_AGENT]}),
                _ => json!({}),
            };
            let answer = json!({"id":request["id"],"ok":true,"data":data});
            write.write_all(format!("{answer}\n").as_bytes()).await.unwrap();
        }
        commands
    });
    let (_tx, exposure) = tokio::sync::watch::channel(crate::control::SessionExposure {
        configured: true,
        blocked: ["chat-off".to_owned()].into_iter().collect(),
        ..crate::control::SessionExposure::default()
    });
    let result = tokio::time::timeout(
        std::time::Duration::from_secs(5),
        answer_notification_reply(
            &path,
            "phone",
            None,
            br#"{"id":"phone-reply","cmd":"notification-reply","notification":12,"text":"do it"}"#,
            Some(&exposure),
        ),
    )
    .await
    .unwrap();
    let result: Value = serde_json::from_str(&result).unwrap();
    assert_eq!(result["ok"], false);
    assert_eq!(result["error_code"], "refused");
    assert!(result["error"].as_str().unwrap().contains("not exposed"));
    let commands = tokio::time::timeout(std::time::Duration::from_secs(5), backend).await.unwrap().unwrap();
    assert!(commands.iter().any(|cmd| cmd == "list-agents"));
    assert!(!commands.iter().any(|cmd| cmd == "send"));
}
