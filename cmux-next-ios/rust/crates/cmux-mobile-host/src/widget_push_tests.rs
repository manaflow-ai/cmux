use super::*;
use crate::auth::{TokenSource, Tokens};
use crate::pairing::TrustedDevice;
use tokio::net::TcpListener;

/// 2026-12-15T10:00:00Z.
const X: u64 = 1_797_328_800;

fn tree() -> Value {
    json!({"ok": true, "data": {"workspaces": [
        {"id": 1, "key": "ws_a", "name": "workspace-1", "title": "", "unread_count": 2, "screens": [
            {"id": 1, "active": true, "active_pane": 10, "panes": [{"id": 10, "active_tab": 0, "tabs": [
                {"surface": 7, "kind": "conversation", "name": "", "title": "about:blank", "tab_resource_id": "tab_0007",
                 "git_branch": "feat-x", "conversation": {"agent_session": {"session": "sess-1", "harness": "claude"}}},
                {"surface": 8, "kind": "pty", "title": "zsh", "cwd": "/Users/me/src/app", "tab_resource_id": "tab_0008"},
                {"surface": 9, "kind": "browser", "title": "Docs"}
            ]}]}]},
        {"id": 2, "name": "Release", "screens": [{"panes": [{"id": 20, "tabs": [
            {"surface": 21, "kind": "pty", "title": "codex", "cwd": "/home/me"}]}]}]},
        {"id": 3, "kind": "home", "name": "Home", "screens": []}
    ]}})
}

fn agents() -> Value {
    json!({"ok": true, "data": {"agents": [
        {"surface": 8, "state": "working", "agent": "codex", "updated_at_ms": X * 1000},
        {"surface": 21, "state": "idle", "agent": "codex"}
    ]}})
}

fn session(pending: u64) -> Value {
    json!({"sessionId": "sess-1", "harness": "claude", "title": "Fix the login bug", "titleSource": "generated",
           "status": "idle", "pendingPermissions": pending, "preview": "Line one\nShould I run the migration?",
           "updatedAt": (X + 60) * 1000})
}

fn question() -> NotifyEvent {
    NotifyEvent {
        event_id: "p-perm1".into(),
        kind: "question".into(),
        agent: Some("Claude".into()),
        session_id: Some("sess-1".into()),
        tab_id: Some("s7".into()),
        title: Some("Run the migration?".into()),
        ..NotifyEvent::default()
    }
}

fn terminal() -> NotifyEvent {
    NotifyEvent {
        event_id: "n-41".into(),
        kind: "terminal".into(),
        agent: Some("Terminal".into()),
        notification_id: Some("41".into()),
        tab_id: Some("s8".into()),
        title: Some("Build done".into()),
        body: Some("All 12 passed".into()),
        ..NotifyEvent::default()
    }
}

fn fed() -> Feed {
    let feed = Feed::default();
    feed.set_tree(&tree());
    feed.set_agents(&agents());
    feed.acpmux_sessions(&json!({"sessions": [session(1)]}));
    feed.note_at(&terminal(), X + 30);
    feed.note_at(&question(), X + 60);
    feed
}

fn is_iso_seconds(text: &str) -> bool {
    let b = text.as_bytes();
    b.len() == 20
        && b[19] == b'Z'
        && b[10] == b'T'
        && [4, 7].iter().all(|&i| b[i] == b'-')
        && [13, 16].iter().all(|&i| b[i] == b':')
        && b.iter().enumerate().all(|(i, c)| [4, 7, 10, 13, 16, 19].contains(&i) || c.is_ascii_digit())
}

/// Every value that is not a string, number, bool, list or object: Swift's `decodeIfPresent`
/// takes null too, but the slice leaves an absent optional out, and a required field is never null.
fn nulls(value: &Value, path: &str, out: &mut Vec<String>) {
    match value {
        Value::Null => out.push(path.to_owned()),
        Value::Array(items) => {
            for (i, v) in items.iter().enumerate() {
                nulls(v, &format!("{path}/{i}"), out);
            }
        }
        Value::Object(map) => {
            for (k, v) in map {
                nulls(v, &format!("{path}/{k}"), out);
            }
        }
        _ => {}
    }
}

#[test]
fn the_slice_is_the_golden_json_the_phone_decodes() {
    let content = fed().content("Studio", &SessionExposure::default());
    let text = plaintext("mac-1", "Studio", 1_797_328_860_123, X + 60, &content);
    let slice: Value = serde_json::from_str(&text).unwrap();
    let golden: Value = serde_json::from_str(include_str!("../tests/fixtures/widget-slice.json")).unwrap();
    assert_eq!(slice, golden, "{text}");
    // `CmuxWidgetSnapshot`'s required fields, in their Swift types.
    for ws in slice["workspaces"].as_array().unwrap() {
        for key in ["id", "name", "mac"] {
            assert!(ws[key].is_string(), "{key}");
        }
        assert!(ws["unread"].is_u64() && ws["agents"].is_u64());
    }
    for agent in slice["agents"].as_array().unwrap() {
        for key in ["id", "name", "kind", "state"] {
            assert!(agent[key].is_string(), "{key}");
        }
        assert!(["claude", "codex", "chief", "other"].contains(&agent["kind"].as_str().unwrap()));
        assert!(["running", "waiting", "idle", "done", "failed"].contains(&agent["state"].as_str().unwrap()));
    }
    for note in slice["notifications"].as_array().unwrap() {
        for key in ["id", "title", "body", "kind", "at"] {
            assert!(note[key].is_string(), "{key}");
        }
        assert!(
            ["question", "permission", "completed", "failed", "info"]
                .contains(&note["kind"].as_str().unwrap())
        );
    }
    // Dates as Swift's `.iso8601` reads them: whole seconds, `Z`.
    let mut dates = vec![slice["takenAt"].as_str().unwrap()];
    for (list, key) in [("workspaces", "updatedAt"), ("agents", "updatedAt"), ("notifications", "at")] {
        dates.extend(slice[list].as_array().unwrap().iter().filter_map(|v| v[key].as_str()));
    }
    assert_eq!(dates.len(), 6);
    assert!(dates.iter().all(|d| is_iso_seconds(d)), "{dates:?}");
    let mut found = Vec::new();
    nulls(&slice, "", &mut found);
    assert!(found.is_empty(), "{found:?}");
}

#[test]
fn dates_are_whole_seconds() {
    assert_eq!(crate::timeline::iso8601_seconds(X), "2026-12-15T10:00:00Z");
    assert_eq!(crate::timeline::iso8601_seconds(0), "1970-01-01T00:00:00Z");
    assert_eq!(iso_ms(X * 1000 + 999), "2026-12-15T10:00:00Z");
}

#[test]
fn an_answered_ask_leaves_and_a_hidden_chat_never_shows() {
    let feed = fed();
    // The person answered: the row says no permission is pending.
    feed.acpmux_message(&json!({"method": "_acpmux/session_changed",
                                "params": {"kind": "permission_resolved", "session": session(0)}}));
    let content = feed.content("Studio", &SessionExposure::default());
    assert_eq!(content.notifications.iter().map(|n| n.id.as_str()).collect::<Vec<_>>(), ["n-41"]);
    assert_eq!(content.agents[0].state, "idle");
    // A new ask marks it waiting again.
    feed.acpmux_message(&json!({"method": "_acpmux/permission_pending",
                                "params": {"sessionId": "sess-1", "permissionId": "p2", "request": {}}}));
    assert_eq!(feed.content("Studio", &SessionExposure::default()).agents[0].state, "waiting");
    // The person turned the chat off for phones: its tab and its notifications are gone.
    feed.note_at(&question(), X + 90);
    let hidden = SessionExposure {
        configured: true,
        blocked: ["sess-1".to_owned()].into_iter().collect(),
        ..SessionExposure::default()
    };
    let content = feed.content("Studio", &hidden);
    assert!(content.agents.iter().all(|a| a.id != "s7"));
    assert!(content.notifications.iter().all(|n| n.id != "p-perm1"));
    assert_eq!(content.workspaces[0].agents, 1);
    // Nor its title, as the name of the workspace it fronts.
    assert!(content.workspaces.iter().all(|w| w.name != "Fix the login bug"), "{:?}", content.workspaces);
}

#[test]
fn agent_states_follow_the_session() {
    let feed = fed();
    let state = |row: Value| {
        feed.acpmux_message(&json!({"method": "_acpmux/session_changed", "params": {"session": row}}));
        feed.content("Studio", &SessionExposure::default())
            .agents
            .iter()
            .find(|a| a.id == "s7")
            .unwrap()
            .state
            .clone()
    };
    let mut row = session(0);
    row["status"] = json!("running");
    assert_eq!(state(row.clone()), "running");
    row["status"] = json!("idle");
    row["lastTurn"] = json!({"status": "failed"});
    assert_eq!(state(row.clone()), "failed");
    row["lastTurn"] = json!({"status": "completed"});
    assert_eq!(state(row.clone()), "done");
    // Purged: the tab stays an agent chat, now idle with its agent's name.
    feed.acpmux_message(&json!({"method": "_acpmux/session_changed",
                                "params": {"kind": "purged", "session": {"sessionId": "sess-1"}}}));
    let agent = feed
        .content("Studio", &SessionExposure::default())
        .agents
        .into_iter()
        .find(|a| a.id == "s7")
        .unwrap();
    assert_eq!((agent.state.as_str(), agent.name.as_str()), ("idle", "Claude"));
    // A terminal whose agent waits on the person (`blocked`).
    feed.daemon_event(
        &json!({"event": "agent-changed", "surface": 21, "state": "blocked", "agent": "claude",
                              "updated_at_ms": (X + 120) * 1000}),
    );
    let content = feed.content("Studio", &SessionExposure::default());
    assert_eq!(content.agents[0].id, "s21");
    assert_eq!((content.agents[0].state.as_str(), content.agents[0].kind.as_str()), ("waiting", "claude"));
    assert_eq!(content.workspaces[0].id, "w2", "newest first");
}

#[test]
fn chat_names_are_never_prompts_or_mux_ids() {
    assert_eq!(chat_name(Some("Fix it"), Some("generated"), None, "claude").as_deref(), Some("Fix it"));
    assert_eq!(chat_name(Some("rm -rf the build"), Some("prompt"), None, "claude"), None);
    assert_eq!(chat_name(None, None, Some("claude-3"), "claude"), None);
    assert_eq!(chat_name(None, None, Some("claude-fork-2"), "claude"), None);
    assert_eq!(chat_name(None, None, Some("optchat-home-1"), "chief"), None);
    assert_eq!(chat_name(None, None, Some("dispatch-019a3f2e"), "codex"), None);
    assert_eq!(chat_name(None, None, Some("Release notes"), "codex").as_deref(), Some("Release notes"));
}

#[test]
fn the_lists_keep_their_limits_newest_first() {
    let tabs: Vec<Value> = (0..3)
        .map(|t| json!({"surface": t, "kind": "conversation", "conversation": {"agent_session": {"session": format!("s{t}")}}}))
        .collect();
    let workspaces: Vec<Value> = (0..60)
        .map(|w| {
            let tabs: Vec<Value> = tabs
                .iter()
                .map(|t| {
                    let mut t = t.clone();
                    let surface = w * 10 + t["surface"].as_u64().unwrap();
                    t["surface"] = json!(surface);
                    t["conversation"]["agent_session"]["session"] = json!(format!("sess-{surface}"));
                    t
                })
                .collect();
            json!({"id": w, "name": format!("ws {w}"), "screens": [{"panes": [{"id": w, "tabs": tabs}]}]})
        })
        .collect();
    let feed = Feed::default();
    feed.set_tree(&json!({"data": {"workspaces": workspaces}}));
    // ASCII words: 200 characters are 200 bytes, so all of it fits one box.
    let long = "word ".repeat(100);
    let rows: Vec<Value> = (0..600u64)
        .map(|s| {
            json!({"sessionId": format!("sess-{s}"), "harness": "codex", "status": "running",
                        "preview": long, "updatedAt": (X + s) * 1000})
        })
        .collect();
    feed.acpmux_sessions(&json!({"sessions": rows}));
    for n in 0..30u64 {
        let event = NotifyEvent {
            event_id: format!("t-{n}"),
            kind: "completed".into(),
            agent: Some("Codex".into()),
            body: Some(long.clone()),
            ..NotifyEvent::default()
        };
        feed.note_at(&event, X + n);
    }
    let content = feed.content("Studio", &SessionExposure::default());
    assert_eq!(content.workspaces.len(), MAX_WORKSPACES);
    assert_eq!(content.agents.len(), MAX_AGENTS);
    assert_eq!(content.notifications.len(), MAX_NOTIFICATIONS);
    assert_eq!(content.workspaces[0].id, "w59");
    assert_eq!(content.workspaces[0].agents, 3);
    assert_eq!(content.agents[0].id, "s592");
    assert_eq!(content.notifications[0].id, "t-29");
    assert!(content.agents.iter().all(|a| a.last_message.as_ref().unwrap().chars().count() <= MAX_TEXT));
    assert!(content.notifications.iter().all(|n| n.body.chars().count() <= MAX_TEXT));
    // Still one box (each 200-character text here is 400 bytes).
    let text = plaintext("mac-1", "Studio", u64::MAX, X, &content);
    assert!(text.len() <= MAX_BOX_PLAINTEXT, "{}", text.len());
}

#[test]
fn an_oversized_slice_is_cut_to_one_box() {
    let agent = |i: usize| Agent {
        id: format!("s{i}"),
        name: "名".repeat(80),
        kind: "other".into(),
        state: "running".into(),
        workspace: Some("場".repeat(80)),
        mac: Some("Studio".into()),
        last_message: Some("文".repeat(200)),
        updated_at: None,
        url: None,
    };
    let mut content = Content { agents: (0..400).map(agent).collect(), ..Content::default() };
    fit(&mut content);
    assert!(!content.agents.is_empty());
    assert_eq!(content.agents[0].id, "s0", "the newest stay");
    let text = plaintext("mac-1", "Studio", u64::MAX, X, &content);
    assert!(text.len() <= MAX_BOX_PLAINTEXT);
    // One more would not fit.
    content.agents.push(agent(999));
    assert!(serde_json::to_string(&content).unwrap().len() + HEADER_BYTES > MAX_BOX_PLAINTEXT);
}

fn phones(count: usize) -> (p256::SecretKey, Vec<(String, String)>) {
    let push = crate::seal::random_secret().unwrap();
    let key = crate::seal::point_hex(&push.public_key());
    (push, (0..count).map(|i| (format!("00000000-0000-4000-8000-{i:012}"), key.clone())).collect())
}

#[test]
fn nineteen_phones_take_three_requests_with_one_seq() {
    let identity = MacIdentity::generate().unwrap();
    let (push, mut phones) = phones(19);
    // A key that is not a point: that phone is left out, the rest still go.
    phones.push(("bad".into(), "04zz".into()));
    let text = plaintext("mac-1", "Studio", 42, X, &fed().content("Studio", &SessionExposure::default()));
    let requests = bodies(&text, "mac-1", &identity, &phones, 42, true);
    let sizes: Vec<usize> = requests.iter().map(|r| r["sealed"].as_object().unwrap().len()).collect();
    assert_eq!(sizes, [8, 8, 3]);
    let mut seen = HashSet::new();
    for request in &requests {
        assert_eq!(request["seq"], 42);
        assert_eq!(request["urgent"], true);
        for (phone, entry) in request["sealed"].as_object().unwrap() {
            assert!(seen.insert(phone.clone()), "{phone} twice");
            let boxed = entry["box"].as_str().unwrap();
            assert!(boxed.len() <= MAX_BOX_CHARS);
            let sig = entry["sig"].as_str().unwrap();
            assert_eq!(sig.len(), 128);
            let message = crate::seal::widget_signature_message("mac-1", phone, 42, boxed);
            assert!(crate::pairing::verify(identity.public_key(), &message, sig));
            let opened =
                crate::seal::open(&push, &crate::seal::widget_context("mac-1", phone, 42), boxed).unwrap();
            assert_eq!(opened, text.as_bytes());
            // Not for another phone or seq.
            assert!(
                crate::seal::open(&push, &crate::seal::widget_context("mac-1", phone, 43), boxed).is_err()
            );
        }
    }
    assert_eq!(seen.len(), 19);
    assert!(!seen.contains("bad"));
    assert!(bodies(&text, "mac-1", &identity, &[], 42, false).is_empty());
}

fn changed(content: &Content, tag: &str) -> Content {
    let mut next = content.clone();
    next.workspaces[1].name = tag.into();
    next
}

#[test]
fn the_pacer_sends_one_slice_per_window_and_the_last_state() {
    let t0 = Instant::now();
    let mut pacer = Pacer::default();
    let a = fed().content("Studio", &SessionExposure::default());
    let a = Content { agents: vec![], notifications: vec![], ..a };
    assert_eq!(pacer.decide(t0, &a), Decision::Send { urgent: false });
    pacer.sent(t0, a.clone(), Outcome::Stored { widget_phones: 1 });
    // Nothing a widget reads changed.
    assert_eq!(pacer.decide(t0 + Duration::from_secs(1), &a), Decision::Skip);
    assert_eq!(pacer.decide(t0 + Duration::from_secs(60), &a), Decision::Skip);
    // A change inside the window waits for its end (trailing edge), then goes.
    let b = changed(&a, "b");
    assert_eq!(pacer.decide(t0 + Duration::from_secs(5), &b), Decision::WaitUntil(t0 + SEND_EVERY));
    assert_eq!(pacer.decide(t0 + SEND_EVERY, &b), Decision::Send { urgent: false });
    let t1 = t0 + SEND_EVERY;
    pacer.sent(t1, b.clone(), Outcome::Stored { widget_phones: 1 });
    // An agent that now waits on the person goes at once, inside the window.
    let mut c = changed(&b, "c");
    c.agents.push(Agent {
        id: "s7".into(),
        name: "Claude".into(),
        kind: "claude".into(),
        state: "waiting".into(),
        workspace: None,
        mac: None,
        last_message: None,
        updated_at: None,
        url: None,
    });
    assert_eq!(pacer.decide(t1 + Duration::from_secs(1), &c), Decision::Send { urgent: true });
    pacer.sent(t1 + Duration::from_secs(1), c.clone(), Outcome::Stored { widget_phones: 1 });
    // Still waiting is not new: an ordinary change after it waits again.
    let d = changed(&c, "d");
    assert!(!urgent(Some(&c), &d));
    assert!(matches!(pacer.decide(t1 + Duration::from_secs(2), &d), Decision::WaitUntil(_)));
    // A new question or permission is urgent; an old one or a finished turn is not.
    let mut e = d.clone();
    e.notifications.push(Notification {
        id: "p-1".into(),
        title: "Claude".into(),
        body: "Deploy?".into(),
        kind: "permission".into(),
        at: "2026-12-15T10:00:00Z".into(),
        url: None,
    });
    assert!(urgent(Some(&d), &e));
    assert!(!urgent(Some(&e), &changed(&e, "f")));
    let mut g = d.clone();
    g.notifications.push(Notification { kind: "completed".into(), ..e.notifications[0].clone() });
    assert!(!urgent(Some(&d), &g));
}

#[test]
fn the_pacer_stops_an_hour_on_404_and_keeps_to_urgent_without_widget_phones() {
    let t0 = Instant::now();
    let base = fed().content("Studio", &SessionExposure::default());
    let calm = Content { notifications: vec![], agents: vec![], ..base.clone() };
    // 404: an hour of nothing, urgent or not.
    let mut pacer = Pacer::default();
    pacer.sent(t0, calm.clone(), Outcome::Off);
    assert_eq!(pacer.decide(t0 + Duration::from_secs(30), &calm), Decision::WaitUntil(t0 + OFF_FOR));
    assert_eq!(pacer.decide(t0 + Duration::from_secs(30), &base), Decision::WaitUntil(t0 + OFF_FOR));
    assert_eq!(pacer.decide(t0 + OFF_FOR, &calm), Decision::Send { urgent: false });
    // widgetPhones 0: only urgent changes for the hour, then the last state.
    let mut pacer = Pacer::default();
    pacer.sent(t0, calm.clone(), Outcome::Stored { widget_phones: 0 });
    let later = changed(&calm, "later");
    assert_eq!(pacer.decide(t0 + Duration::from_secs(60), &later), Decision::WaitUntil(t0 + QUIET_FOR));
    assert_eq!(pacer.decide(t0 + Duration::from_secs(60), &base), Decision::Send { urgent: true });
    assert_eq!(pacer.decide(t0 + QUIET_FOR, &later), Decision::Send { urgent: false });
    // A phone again: the quiet hour ends.
    pacer.sent(t0 + QUIET_FOR, later.clone(), Outcome::Stored { widget_phones: 2 });
    let next = changed(&later, "next");
    assert_eq!(pacer.decide(t0 + QUIET_FOR + SEND_EVERY, &next), Decision::Send { urgent: false });
}

#[test]
fn the_pacer_backs_off_after_failures_even_for_urgent() {
    let t0 = Instant::now();
    let base = fed().content("Studio", &SessionExposure::default());
    let mut pacer = Pacer::default();
    pacer.sent(t0, base.clone(), Outcome::Failed);
    assert_eq!(pacer.decide(t0 + Duration::from_secs(1), &base), Decision::WaitUntil(t0 + SEND_EVERY));
    pacer.sent(t0 + SEND_EVERY, base.clone(), Outcome::Failed);
    assert_eq!(pacer.decide(t0 + SEND_EVERY, &base), Decision::WaitUntil(t0 + SEND_EVERY + SEND_EVERY * 2));
    for _ in 0..20 {
        pacer.sent(t0, base.clone(), Outcome::Failed);
    }
    assert_eq!(pacer.decide(t0, &base), Decision::WaitUntil(t0 + RETRY_MAX));
    // The failed slice was never sent: it goes when the wait ends.
    assert_eq!(pacer.decide(t0 + RETRY_MAX, &base), Decision::Send { urgent: true });
}

#[test]
fn seq_always_grows() {
    let mut pacer = Pacer::default();
    assert_eq!(pacer.next_seq(1000), 1000);
    assert_eq!(pacer.next_seq(1000), 1001);
    assert_eq!(pacer.next_seq(900), 1002);
    assert_eq!(pacer.next_seq(5000), 5000);
}

#[test]
fn answers_become_an_outcome() {
    let ok = |phones: Value| -> Result<Value, ApiError> {
        Ok(json!({"stored": 1, "pushed": 1, "widgetPhones": phones}))
    };
    assert_eq!(outcome(&[ok(json!(0)), ok(json!(2))]), Outcome::Stored { widget_phones: 2 });
    assert_eq!(outcome(&[ok(json!(0))]), Outcome::Stored { widget_phones: 0 });
    assert_eq!(outcome(&[Ok(json!({"stored": 1}))]), Outcome::Stored { widget_phones: 1 });
    let off = Err(ApiError::Status { status: 404, body: r#"{"error":"widget_push.off"}"#.into() });
    assert_eq!(outcome(&[ok(json!(1)), off]), Outcome::Off);
    let failed = Err(ApiError::Status { status: 500, body: String::new() });
    assert_eq!(outcome(&[ok(json!(1)), failed]), Outcome::Failed);
    assert_eq!(outcome(&[Err(ApiError::Http("reset".into()))]), Outcome::Failed);
}

/// Answers each request with `status` and `answer`; sends its path and JSON body.
fn backend(
    listener: TcpListener,
    status: &'static str,
    answer: Value,
) -> tokio::sync::mpsc::UnboundedReceiver<(String, Value)> {
    use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
    let (tx, rx) = tokio::sync::mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            let (tx, answer) = (tx.clone(), answer.to_string());
            tokio::spawn(async move {
                let mut buf = Vec::new();
                let mut chunk = [0u8; 8192];
                loop {
                    let Ok(n) = socket.read(&mut chunk).await else { return };
                    if n == 0 {
                        return;
                    }
                    buf.extend_from_slice(&chunk[..n]);
                    let Some(end) = buf.windows(4).position(|w| w == b"\r\n\r\n") else { continue };
                    let head = String::from_utf8_lossy(&buf[..end]).to_string();
                    let length = head
                        .to_ascii_lowercase()
                        .lines()
                        .find_map(|l| l.strip_prefix("content-length:").map(|v| v.trim().to_owned()))
                        .and_then(|v| v.parse::<usize>().ok())
                        .unwrap_or(0);
                    if buf.len() < end + 4 + length {
                        continue;
                    }
                    let line = head.lines().next().unwrap_or_default().to_owned();
                    let body = serde_json::from_slice(&buf[end + 4..end + 4 + length]).unwrap_or_default();
                    let _ = tx.send((line, body));
                    let response = format!(
                        "HTTP/1.1 {status}\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{answer}",
                        answer.len()
                    );
                    let _ = socket.write_all(response.as_bytes()).await;
                    return;
                }
            });
        }
    });
    rx
}

fn sender(base_url: String, feed: Arc<Feed>, phones: &[(String, String)], identity: MacIdentity) -> Sender {
    let keys = PushKeys::memory();
    for (phone, key) in phones {
        keys.set(phone, "identity", key);
    }
    let trust = DeviceTrust {
        devices: phones
            .iter()
            .map(|(id, _)| TrustedDevice {
                id: id.clone(),
                identity_key: "identity".into(),
                ..Default::default()
            })
            .collect(),
        denied: vec![],
    };
    let (token_tx, token_rx) = watch::channel(Some("access-token".to_owned()));
    std::mem::forget(token_tx);
    let (identity_tx, identity_rx) = watch::channel(Some(identity));
    std::mem::forget(identity_tx);
    let (trust_tx, trust_rx) = watch::channel(Some(trust));
    std::mem::forget(trust_tx);
    Sender {
        feed,
        base_url,
        build_space: None,
        mac: "mac-1".into(),
        mac_name: "Studio".into(),
        tokens: Arc::new(Tokens::new(TokenSource::Supplied(token_rx))),
        identity: identity_rx,
        trust: trust_rx,
        push_keys: Arc::new(keys),
        session_exposure: None,
    }
}

#[tokio::test]
async fn a_change_puts_a_sealed_slice_and_a_404_stops_it() {
    use tokio::time::timeout;
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let mut requests = backend(listener, "200 OK", json!({"stored": 1, "pushed": 1, "widgetPhones": 1}));
    let identity = MacIdentity::generate().unwrap();
    let public = identity.public_key().to_owned();
    let (push, phones) = phones(1);
    let phone = phones[0].0.clone();
    let feed = Arc::new(fed());
    let task = tokio::spawn(run(sender(base_url, Arc::clone(&feed), &phones, identity)));
    let (line, body) = timeout(Duration::from_secs(5), requests.recv()).await.unwrap().unwrap();
    assert!(line.starts_with("PUT /v1/devices/mac-1/widget-snapshot "), "{line}");
    let seq = body["seq"].as_u64().unwrap();
    // The question is new: the first slice is urgent.
    assert_eq!(body["urgent"], true);
    let entry = &body["sealed"][&phone];
    let boxed = entry["box"].as_str().unwrap();
    let message = crate::seal::widget_signature_message("mac-1", &phone, seq, boxed);
    assert!(crate::pairing::verify(&public, &message, entry["sig"].as_str().unwrap()));
    let opened: Value = serde_json::from_slice(
        &crate::seal::open(&push, &crate::seal::widget_context("mac-1", &phone, seq), boxed).unwrap(),
    )
    .unwrap();
    assert_eq!(
        (opened["v"].as_u64(), opened["mac"].as_str(), opened["macName"].as_str()),
        (Some(1), Some("mac-1"), Some("Studio"))
    );
    assert_eq!(opened["seq"].as_u64(), Some(seq));
    assert_eq!(opened["agents"][0]["state"], "waiting");
    // Nothing a widget reads changed: nothing more goes.
    feed.set_tree(&tree());
    assert!(timeout(Duration::from_millis(300), requests.recv()).await.is_err());
    task.abort();

    // A Worker with widget push off answers 404: one request, then quiet for the hour.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let mut requests = backend(listener, "404 Not Found", json!({"error": "widget_push.off"}));
    let feed = Arc::new(fed());
    let identity = MacIdentity::generate().unwrap();
    let task = tokio::spawn(run(sender(base_url, Arc::clone(&feed), &phones, identity)));
    assert!(timeout(Duration::from_secs(5), requests.recv()).await.unwrap().is_some());
    feed.note_at(
        &NotifyEvent { event_id: "p-new".into(), kind: "permission".into(), ..NotifyEvent::default() },
        X + 99,
    );
    assert!(timeout(Duration::from_millis(300), requests.recv()).await.is_err());
    task.abort();
}
