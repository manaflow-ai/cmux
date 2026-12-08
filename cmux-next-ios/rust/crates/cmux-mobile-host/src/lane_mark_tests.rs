//! hostd's mark on a phone's or a machine peer's daemon connection, and the lane's agent verbs on
//! a daemon older than the lane.

use super::*;
use tokio::io::BufReader;

/// T45: the mark is one `set-client-info` with `remote: true`, the link's device id and, on a
/// phone's lane, the phone lane capability (the daemon then names the phone to acpmux, which
/// applies its Full access); it is done only when the daemon answers it; a refusal, or a daemon
/// that closes first, refuses the channel, so no phone line reaches a connection the daemon
/// treats as the Mac's own.
#[tokio::test]
async fn the_remote_mark_waits_for_its_answer_and_a_refusal_refuses_the_channel() {
    let mark = |reply: &str| {
        let reply = reply.to_owned();
        async move {
            let mut read = std::io::Cursor::new(reply.into_bytes());
            let mut write = Vec::new();
            let result = mark_remote(&mut read, &mut write, "phone-7", Lane::Phone, "main").await;
            let sent: Vec<Value> = String::from_utf8(write)
                .unwrap()
                .lines()
                .map(|line| serde_json::from_str(line).unwrap())
                .collect();
            (result, sent)
        }
    };
    let answered = format!(
        "{}\nnot json\n{}\n",
        serde_json::json!({"event":"client-changed"}),
        serde_json::json!({"id":REMOTE_MARK_ID,"ok":true,"data":{}})
    );
    let (result, sent) = mark(&answered).await;
    assert!(result.is_ok());
    assert_eq!(
        sent,
        [serde_json::json!({"cmd":"set-client-info","id":REMOTE_MARK_ID,"remote":true,"device_id":"phone-7",
                "capabilities":["phone-lane-v1"]})]
    );
    let refused = format!("{}\n", serde_json::json!({"id":REMOTE_MARK_ID,"ok":false,"error":"no"}));
    assert_eq!(mark(&refused).await.0.unwrap_err().code, "unavailable");
    // Another request's answer is not the mark's; the daemon closes before answering it.
    let other = format!("{}\n", serde_json::json!({"id":"p1","ok":true}));
    assert_eq!(mark(&other).await.0.unwrap_err().code, "unavailable");
    assert_eq!(mark("").await.0.unwrap_err().code, "unavailable");
    // A daemon that keeps the connection open and never answers: refused once the wait ends.
    let (daemon, hostd) = tokio::io::duplex(1024);
    let (read, mut write) = tokio::io::split(hostd);
    let mut read = BufReader::new(read);
    let waited =
        mark_remote_within(&mut read, &mut write, "phone-7", Lane::Phone, "main", Duration::from_millis(50))
            .await;
    assert_eq!(waited.unwrap_err().code, "unavailable");
    drop(daemon);
}

/// T45: a machine peer's lane is marked remote with its device id, never as a phone's lane:
/// acpmux has no phone record for it, and the daemon names no phone on its links.
/// T45: a phone's Chief lane is marked that phone's lane before its first line, so the
/// Chief's owner names the phone on each acpmux link for its agent verbs; it is not marked a
/// remote device's (the Chief's owner keeps no incognito workspace).
#[tokio::test]
async fn a_phones_chief_lane_is_marked_its_lane_but_not_remote() {
    let answered = format!("{}\n", serde_json::json!({"id":REMOTE_MARK_ID,"ok":true,"data":{}}));
    let mut read = std::io::Cursor::new(answered.into_bytes());
    let mut write = Vec::new();
    mark_remote(&mut read, &mut write, "phone-7", Lane::Chief, "chief").await.unwrap();
    let sent: Value = serde_json::from_str(String::from_utf8(write).unwrap().trim()).unwrap();
    assert_eq!(
        sent,
        serde_json::json!({"cmd":"set-client-info","id":REMOTE_MARK_ID,"device_id":"phone-7",
            "capabilities":["phone-lane-v1"]})
    );
}

#[tokio::test]
async fn a_machine_lanes_mark_declares_no_phone_lane() {
    let answered = format!("{}\n", serde_json::json!({"id":REMOTE_MARK_ID,"ok":true,"data":{}}));
    let mut read = std::io::Cursor::new(answered.into_bytes());
    let mut write = Vec::new();
    mark_remote(&mut read, &mut write, "machine-3", Lane::Machine, "main").await.unwrap();
    let sent: Value = serde_json::from_str(String::from_utf8(write).unwrap().trim()).unwrap();
    assert_eq!(
        sent,
        serde_json::json!({"cmd":"set-client-info","id":REMOTE_MARK_ID,"remote":true,"device_id":"machine-3"})
    );
}

/// T45: the daemon says back the phone a lane serves (`data.phone_lane`); a daemon older than the
/// lane drops the capability and says nothing, or another phone, and the lane is then
/// [`Marked::Outdated`]. A machine peer's lane is no phone's: served whatever the answer says.
#[tokio::test]
async fn a_daemon_that_says_the_phone_back_serves_its_lane() {
    let marked = |lane: Lane, data: Value| async move {
        let answered = format!("{}\n", json!({"id": REMOTE_MARK_ID, "ok": true, "data": data}));
        let mut read = std::io::Cursor::new(answered.into_bytes());
        mark_remote(&mut read, &mut Vec::new(), "phone-7", lane, "main").await.unwrap()
    };
    for lane in [Lane::Phone, Lane::Chief] {
        assert_eq!(marked(lane, json!({"phone_lane": "phone-7"})).await, Marked::Served, "{lane:?}");
        assert_eq!(marked(lane, json!({})).await, Marked::Outdated, "{lane:?}");
        assert_eq!(marked(lane, json!({"phone_lane": "phone-8"})).await, Marked::Outdated, "{lane:?}");
        assert_eq!(marked(lane, json!({"phone_lane": true})).await, Marked::Outdated, "{lane:?}");
    }
    assert_eq!(marked(Lane::Machine, json!({})).await, Marked::Served);
}

/// T45: on a lane whose daemon is older than it, hostd refuses each agent verb itself (the daemon
/// would run it on its own link, as the Mac app's), keeping the request's id and its protocol's
/// error shape; every other request goes on. On a lane the daemon serves, nothing is refused here.
/// hostd ships with the app, so a daemon older than it is the app's update still handing over to
/// a new daemon: `daemon.updating`, retryable, said as a Mac finishing an update, never as a Mac
/// to update.
/// What the phone is told while this Mac's cmux finishes an update (the Mac's English, which an
/// iPhone without its own words for `daemon.updating` shows).
const UPDATING_COPY: &str = "cmux on this Mac is finishing an update; try again in a moment";

#[test]
fn on_a_daemon_older_than_the_lane_only_the_agent_verbs_are_refused() {
    let agent = [
        json!({"id": "a1", "cmd": "agent-session-start", "surface": 3}),
        json!({"id": "a2", "cmd": "agent-session-trust", "surface": 3}),
        json!({"id": "a3", "cmd": "mobile-chat-send", "session_id": "s"}),
        json!({"id": "a4", "cmd": "agent-transfer-info", "surface": 3}),
        json!({"id": "a5", "cmd": "agent-update-apply", "ids": []}),
        json!({"id": "a6", "cmd": "chat-folder-add", "session": "s", "path": "/tmp"}),
    ];
    for request in &agent {
        let line = request.to_string();
        assert_eq!(Marked::Served.refusal(line.as_bytes()), None, "{request}");
        let answer = Marked::Outdated.refusal(line.as_bytes()).expect("refused");
        assert_eq!(answer.last(), Some(&b'\n'));
        let answer: Value = serde_json::from_slice(&answer).unwrap();
        assert_eq!(answer["id"], request["id"], "{answer}");
        assert_eq!(answer["ok"], json!(false), "{answer}");
        assert_eq!(answer["error_code"], json!("not_trusted"), "{answer}");
        assert_eq!(answer["data"], json!({"reason": "daemon.updating", "retryable": true}), "{answer}");
        assert_eq!(answer["error"], json!(UPDATING_COPY), "{answer}");
    }
    for operation in ["agent.message.send", "diff.comments.send"] {
        let request = json!({"protocol": "cmux.protocol/2", "type": "request", "id": "r1",
            "operation": operation, "params": {}});
        let answer = Marked::Outdated.refusal(request.to_string().as_bytes()).expect(operation);
        let answer: Value = serde_json::from_slice(&answer).unwrap();
        assert_eq!(answer["id"], json!("r1"), "{answer}");
        assert_eq!(answer["type"], json!("response"), "{answer}");
        assert_eq!(answer["error"]["details"]["reason"], json!("daemon.updating"), "{answer}");
        assert_eq!(answer["error"]["message"], json!(UPDATING_COPY), "{answer}");
        assert_eq!(answer["error"]["retryable"], json!(true), "{answer}");
    }
    let others = [
        json!({"id": "o1", "cmd": "identify"}),
        json!({"id": "o2", "cmd": "list-workspaces"}),
        json!({"id": "o3", "cmd": "new-conversation-tab", "pane": 1}),
        json!({"id": "o4", "cmd": "set-client-info", "capabilities": []}),
        json!({"protocol": "cmux.protocol/2", "type": "request", "id": "o5",
            "operation": "sidebar_layout.get", "params": {}}),
    ];
    for request in &others {
        assert_eq!(Marked::Outdated.refusal(request.to_string().as_bytes()), None, "{request}");
    }
    assert_eq!(Marked::Outdated.refusal(b"not json"), None);
}
