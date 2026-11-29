use super::*;
use crate::auth::{TokenSource, Tokens};
use crate::control::SessionExposure;
use crate::notify_content::PlaceMap;
use cmux_mobile_link::api::{NotifyChoice, NotifyQuestion};
use tokio::net::TcpListener;
use tokio::sync::watch;
use tokio::time::{Duration, timeout};

#[test]
fn batches_follow_a_lead_that_went_out() {
    assert!(batches_follow(
        &json!({"configured": true, "sent": 20, "failed": 0, "dropped": 0, "wants": [], "batches": true})
    ));
    assert!(!batches_follow(&json!({"configured": false, "sent": 0})));
    assert!(!batches_follow(&json!({"configured": true, "sent": 0, "coalesced": true})));
    // A Worker from before batches: the lead's 20 phones get it, and no phone twice.
    assert!(!batches_follow(
        &json!({"configured": true, "sent": 20, "failed": 0, "dropped": 0, "wants": []})
    ));
}

/// The push watch never asks acpmux for its whole list in one reply: a first page, the rest
/// by its cursor.
#[test]
fn the_watch_asks_for_its_first_page_only() {
    let request = watch_request();
    assert_eq!(request["method"], "_acpmux/watch");
    assert_eq!(request["params"]["enabled"], true);
    assert_eq!(request["params"]["limit"], WATCH_PAGE_ROWS);
}

fn watch() -> Value {
    json!({"sessions":[
        {"sessionId":"s1","harness":"claude-code","cwd":"/Users/me/secret-dir/cmuxterm-hq","name":"fix the bug"},
        {"sessionId":"c1","harness":"chief","cwd":"/Users/me"}
    ]})
}

#[test]
fn exposure_policy_blocks_disabled_chat_and_unbound_agent_hooks() {
    let state = SessionExposure {
        configured: true,
        blocked: ["chat-off".to_owned()].into_iter().collect(),
        ..SessionExposure::default()
    };
    let blocked = NotifyEvent { session_id: Some("chat-off".into()), ..NotifyEvent::default() };
    assert!(!exposure_allows(&state, &blocked));

    let unbound_agent = NotifyEvent { agent: Some("Claude".into()), ..NotifyEvent::default() };
    assert!(!exposure_allows(&state, &unbound_agent));

    let terminal = NotifyEvent { agent: Some("Terminal".into()), ..NotifyEvent::default() };
    assert!(exposure_allows(&state, &terminal));

    // The Mac app's own Feed request (a held PR) is Mac-wide, as a terminal's is (#33818).
    let feed = crate::needs_you::push_event(&crate::needs_you::Request {
        id: "fi_held".into(),
        title: "Held for your trial".into(),
        body: String::new(),
        kind: "review".into(),
        source: "GitHub".into(),
        url: None,
        created_at_ms: 0,
    });
    assert!(exposure_allows(&state, &feed));
}

#[test]
fn exposure_policy_keeps_native_terminal_agent_notifications() {
    use crate::notify_content::Place;
    use crate::notify_terminal::TerminalClassifier;

    let state = SessionExposure {
        configured: true,
        blocked: ["unrelated-chat".to_owned()].into_iter().collect(),
        ..SessionExposure::default()
    };
    let places = Places::default();
    let mut map = PlaceMap::default();
    map.surfaces.insert(
        7,
        Place {
            workspace_id: "ws_a".into(),
            workspace: "Project".into(),
            tab_id: "s7".into(),
            terminal: true,
        },
    );
    places.set(map);
    for agent in ["Claude", "Codex"] {
        let mut classifier = TerminalClassifier::default();
        let event = json!({"event":"notification","notification":41,"surface":7,
                           "source":"agent","title":format!("{agent} finished"),
                           "body":"Ready","desktop":true});
        let notification = classifier.handle_at(&event, &places, Instant::now()).unwrap();
        assert_eq!(notification.agent.as_deref(), Some(agent));
        assert_eq!(notification.session_id, None);
        assert_eq!(notification.notification_id.as_deref(), Some("41"));
        assert!(exposure_allows(&state, &notification));
    }
}

#[test]
fn exposure_policy_unavailable_fails_closed_for_every_notification() {
    let state = SessionExposure { available: false, configured: true, ..SessionExposure::default() };
    let event = NotifyEvent { session_id: Some("chat".into()), ..NotifyEvent::default() };
    assert!(!exposure_allows(&state, &event));
}

#[tokio::test]
async fn reporter_rechecks_after_token_wait_when_chat_is_revoked() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let (token_tx, token_rx) = watch::channel(None);
    let tokens = Arc::new(Tokens::new(TokenSource::Supplied(token_rx)));
    let (exposure_tx, exposure_rx) = watch::channel(SessionExposure::default());
    let reporter = Reporter::new(base_url, "mac-1".into(), tokens).with_session_exposure(Some(exposure_rx));

    reporter.send(NotifyEvent {
        event_id: "e1".into(),
        kind: "completed".into(),
        session_id: Some("chat-off".into()),
        ..NotifyEvent::default()
    });
    // Keep the supplied-token lookup suspended, then revoke the chat before
    // releasing it. The final policy check must run after this await.
    tokio::time::sleep(Duration::from_millis(50)).await;
    exposure_tx.send_replace(SessionExposure {
        configured: true,
        blocked: ["chat-off".to_owned()].into_iter().collect(),
        ..SessionExposure::default()
    });
    token_tx.send_replace(Some("access-token".into()));

    assert!(timeout(Duration::from_millis(200), listener.accept()).await.is_err());

    // A visible chat still uses the same route, so this also proves the
    // negative result above was the exposure guard rather than a dead
    // token or HTTP path.
    exposure_tx.send_replace(SessionExposure { configured: true, ..SessionExposure::default() });
    reporter.send(NotifyEvent {
        event_id: "e2".into(),
        kind: "completed".into(),
        session_id: Some("chat-on".into()),
        ..NotifyEvent::default()
    });
    assert!(timeout(Duration::from_millis(200), listener.accept()).await.is_ok());
}

/// Answers every request on `listener` with `answer`, and sends each request's JSON body.
fn notify_backend(listener: TcpListener, answer: Value) -> tokio::sync::mpsc::UnboundedReceiver<Value> {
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
                    let head = String::from_utf8_lossy(&buf[..end]).to_ascii_lowercase();
                    let length = head
                        .lines()
                        .find_map(|l| l.strip_prefix("content-length:"))
                        .and_then(|v| v.trim().parse::<usize>().ok())
                        .unwrap_or(0);
                    if buf.len() < end + 4 + length {
                        continue;
                    }
                    let _ =
                        tx.send(serde_json::from_slice(&buf[end + 4..end + 4 + length]).unwrap_or_default());
                    let response = format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{answer}",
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

/// A reporter whose sealer has `count` paired phones, each with a push key.
fn sealing_reporter(base_url: String, count: usize) -> (Reporter, Vec<String>) {
    use crate::pairing::{DeviceTrust, MacIdentity, TrustedDevice};
    let push = crate::seal::random_secret().unwrap();
    let push_key = crate::seal::point_hex(&push.public_key());
    let phones: Vec<String> = (0..count).map(|i| format!("00000000-0000-4000-8000-{i:012}")).collect();
    let keys = crate::push_keys::PushKeys::memory();
    for phone in &phones {
        keys.set(phone, "identity", &push_key);
    }
    let trust = DeviceTrust {
        devices: phones
            .iter()
            .map(|id| TrustedDevice { id: id.clone(), identity_key: "identity".into(), ..Default::default() })
            .collect(),
        denied: vec![],
    };
    let sealer = crate::sealed_notify::Sealer {
        mac: "mac-1".into(),
        identity: watch::channel(Some(MacIdentity::generate().unwrap())).1,
        trust: watch::channel(Some(trust)).1,
        push_keys: Arc::new(keys),
        acpmux: crate::config::AcpmuxTarget::Fixed { url: "ws://127.0.0.1:9".into(), token: None },
    };
    let (token_tx, token_rx) = watch::channel(Some("access-token".to_owned()));
    // The token stays supplied for the test's life.
    std::mem::forget(token_tx);
    let tokens = Arc::new(Tokens::new(TokenSource::Supplied(token_rx)));
    (Reporter::new(base_url, "mac-1".into(), tokens).with_sealer(Some(Arc::new(sealer))), phones)
}

#[tokio::test]
async fn twenty_five_paired_phones_all_get_their_sealed_push() {
    // Before batching, one request carried all 25 boxes and the backend
    // refused it (at most 20 per request): no phone got the push.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let mut posted = notify_backend(
        listener,
        json!({"configured": true, "sent": 1, "failed": 0, "dropped": 0, "wants": ["completed"], "batches": true}),
    );
    let (reporter, phones) = sealing_reporter(base_url, 25);
    reporter.send(NotifyEvent { event_id: "e25".into(), kind: "completed".into(), ..NotifyEvent::default() });
    let mut bodies = Vec::new();
    for _ in 0..2 {
        bodies.push(timeout(Duration::from_secs(5), posted.recv()).await.unwrap().unwrap());
    }
    assert!(timeout(Duration::from_millis(200), posted.recv()).await.is_err(), "only a lead and one batch");
    for body in &bodies {
        assert!(
            body["sealed"].as_object().unwrap().len() <= 20,
            "the backend refuses more boxes in one request"
        );
        assert_eq!(body["eventId"], "e25");
    }
    assert!(bodies[0].get("batch").is_none());
    assert_eq!(bodies[1]["batch"], 1);
    let mut reached: Vec<String> =
        bodies.iter().flat_map(|b| b["sealed"].as_object().unwrap().keys().cloned()).collect();
    reached.sort();
    assert_eq!(reached, phones, "every phone has exactly one box");
}

#[tokio::test]
async fn a_worker_from_before_batches_gets_only_the_lead() {
    // It ignores `batch`: a batch would reach every phone a second time.
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let mut posted = notify_backend(
        listener,
        json!({"configured": true, "sent": 20, "failed": 0, "dropped": 0, "wants": ["completed"]}),
    );
    let (reporter, _) = sealing_reporter(base_url, 25);
    reporter.send(NotifyEvent {
        event_id: "e-old".into(),
        kind: "completed".into(),
        ..NotifyEvent::default()
    });
    let lead = timeout(Duration::from_secs(5), posted.recv()).await.unwrap().unwrap();
    assert_eq!(lead["sealed"].as_object().unwrap().len(), 20);
    assert!(timeout(Duration::from_millis(300), posted.recv()).await.is_err());
}

#[tokio::test]
async fn a_coalesced_lead_sends_no_batches() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let mut posted = notify_backend(
        listener,
        json!({"configured": true, "sent": 0, "coalesced": true, "wants": ["completed"], "batches": true}),
    );
    let (reporter, _) = sealing_reporter(base_url, 45);
    reporter.send(NotifyEvent { event_id: "e45".into(), kind: "completed".into(), ..NotifyEvent::default() });
    let lead = timeout(Duration::from_secs(5), posted.recv()).await.unwrap().unwrap();
    assert_eq!(lead["batchedPhones"].as_array().unwrap().len(), 25);
    assert!(timeout(Duration::from_millis(300), posted.recv()).await.is_err());
}

#[test]
fn questions_permissions_and_turns_carry_what_the_person_acts_on() {
    let mut c = Classifier::default();
    c.load(&watch());
    let question = c
        .handle(&json!({"method":"_acpmux/permission_pending","params":{"sessionId":"s1","permissionId":"perm/1","request":{"toolCall":{"title":"Question","_meta":{"claude":{"tool":"AskUserQuestion"}},"rawInput":{"questions":[{"question":"Deploy to staging?","header":"Deploy","options":[{"label":"Yes"},{"label":"No"}]}]}}}}}))
        .unwrap();
    assert_eq!(
        question,
        NotifyEvent {
            event_id: "p-perm1".into(),
            kind: "question".into(),
            agent: Some("Claude".into()),
            place: Some("cmuxterm-hq".into()),
            session_id: Some("s1".into()),
            // "perm/1" is no id the Worker accepts: dropped, never changed.
            permission_id: None,
            title: Some("Deploy to staging?".into()),
            questions: vec![NotifyQuestion {
                question: "Deploy to staging?".into(),
                header: Some("Deploy".into()),
                multi_select: false,
                allows_other: true,
                options: vec![
                    NotifyChoice { label: "Yes".into(), description: None },
                    NotifyChoice { label: "No".into(), description: None },
                ],
            }],
            state: Some("waiting".into()),
            ..NotifyEvent::default()
        }
    );
    // Never the session's path or its name (the person's prompt).
    let body = serde_json::to_string(&question).unwrap();
    assert!(!body.contains("secret-dir") && !body.contains("fix the bug"));
    // The same ask again (a re-watch) is not pushed twice.
    assert!(c.handle(&json!({"method":"_acpmux/permission_pending","params":{"sessionId":"s1","permissionId":"perm/1","request":{}}})).is_none());
    let permission = c
        .handle(&json!({"method":"_acpmux/permission_pending","params":{"sessionId":"s1","permissionId":"p2","request":{"toolCall":{"title":"rm -rf build","rawInput":{"command":"rm -rf build","env":{"TOKEN":"sk-123"}}},"options":[{"optionId":"a1","name":"Allow once","kind":"allow_once"},{"optionId":"a2","name":"Always allow","kind":"allow_always"},{"optionId":"r1","name":"Deny","kind":"reject_once"}]}}}))
        .unwrap();
    assert_eq!(permission.kind, "permission");
    assert_eq!(
        (permission.title.as_deref(), permission.permission_id.as_deref()),
        (Some("rm -rf build"), Some("p2"))
    );
    assert_eq!(
        permission.options.iter().map(|o| (o.id.as_str(), o.kind.as_deref())).collect::<Vec<_>>(),
        [("a1", Some("allow_once")), ("a2", Some("allow_always")), ("r1", Some("reject_once")),]
    );
    assert!(permission.questions.is_empty());
    // Tool arguments beyond the title never leave.
    assert!(!serde_json::to_string(&permission).unwrap().contains("sk-123"));
    let done = c
        .handle(&json!({"method":"_acpmux/session_changed","params":{"recordKind":"turn_result","seq":9,"session":{"sessionId":"s1","harness":"claude-code","cwd":"/x/repo","lastTurn":{"turnId":"t9","status":"completed"},"preview":"Fixed the flaky test.\nAll 31 pass."}}}))
        .unwrap();
    assert_eq!(
        (done.kind.as_str(), done.event_id.as_str(), done.place.as_deref()),
        ("completed", "t-s1-t9", Some("repo"))
    );
    assert_eq!(done.tail, ["Fixed the flaky test.", "All 31 pass."]);
    assert_eq!(done.state.as_deref(), Some("finished"));
    let failed = c
        .handle(&json!({"method":"_acpmux/session_changed","params":{"recordKind":"turn_result","session":{"sessionId":"s1","lastTurn":{"turnId":"t10","status":"failed","errorText":"Rate limited\n(429)"}}}}))
        .unwrap();
    assert_eq!(failed.kind, "failed");
    assert_eq!(
        (failed.state.as_deref(), failed.body.as_deref()),
        (Some("failed"), Some("Rate limited (429)"))
    );
    assert!(c
        .handle(&json!({"method":"_acpmux/session_changed","params":{"recordKind":"turn_result","session":{"sessionId":"s1","lastTurn":{"turnId":"t11","status":"cancelled"}}}}))
        .is_none());
    let chief = c
        .handle(&json!({"method":"_acpmux/session_changed","params":{"recordKind":"turn_result","session":{"sessionId":"c1","harness":"chief","lastTurn":{"turnId":"x","status":"completed"}}}}))
        .unwrap();
    assert_eq!((chief.kind.as_str(), chief.agent.as_deref()), ("chief", Some("Chief")));
    // Other record kinds are not pushed.
    assert!(c.handle(&json!({"method":"_acpmux/session_changed","params":{"recordKind":"message","session":{"sessionId":"s1"}}})).is_none());
}

#[test]
fn a_chief_reply_names_its_conversation_and_says_its_first_lines() {
    let mut c = Classifier::default();
    let reply = json!({"sessionId":"ct1","harness":"claude","cwd":"/Users/me/.cmux/chief","preview":"Both branches merged.\nGates are green.",
        "tags":{"cmux.chief":"c39c6f72","cmux.chief.role":"turn"},"lastTurn":{"turnId":"a","status":"completed"}});
    let e = c.handle_at(&turn_msg(reply), Instant::now()).unwrap();
    assert_eq!(e.kind, "chief");
    assert_eq!(e.conversation_id.as_deref(), Some("c39c6f72"));
    assert_eq!(e.body.as_deref(), Some("Both branches merged. Gates are green."));
    assert_eq!(e.tail, ["Both branches merged.", "Gates are green."]);
}

/// Lawrence, 2026-11-20: a Chief reply's push banner said its raw Markdown (a before/after table read
/// "| | Before | After ||---|…"). The banner says its words, as the apps preview the same reply.
#[test]
fn a_finished_turn_push_says_its_last_lines_in_words() {
    // a1317, 2026-11-21: an agent's finished-turn push showed its last lines as Markdown.
    let mut c = Classifier::default();
    let preview = "Done. See [PR 12](https://github.com/manaflow-ai/cmux/pull/12).\n| | Before | After |\n|---|---|---|\n| Light | ![b](/tmp/b.png) | ![a](/tmp/a.png) |\n**All** 31 pass.";
    let done = c
        .handle(&json!({"method":"_acpmux/session_changed","params":{"recordKind":"turn_result","session":{"sessionId":"s7","harness":"claude-code","cwd":"/x/repo","lastTurn":{"turnId":"t1","status":"completed"},"preview":preview}}}))
        .unwrap();
    assert_eq!(done.kind, "completed");
    assert_eq!(done.tail, ["Done. See PR 12.", "Table: Before / After", "All 31 pass."]);
}

#[test]
fn a_chief_reply_push_says_its_words_not_its_markdown() {
    let mut c = Classifier::default();
    let preview = "**Done.** See [PR 12](https://github.com/manaflow-ai/cmux/pull/12).\n\n| | Before | After |\n|---|---|---|\n| Light | ![b](/tmp/b.png) | ![a](/tmp/a.png) |";
    let reply = json!({"sessionId":"ct2","harness":"claude","preview":preview,
        "tags":{"cmux.chief":"c39c6f72","cmux.chief.role":"turn"},"lastTurn":{"turnId":"b","status":"completed"}});
    let e = c.handle_at(&turn_msg(reply), Instant::now()).unwrap();
    assert_eq!(e.kind, "chief");
    assert_eq!(e.body.as_deref(), Some("Done. See PR 12. Table: Before / After"));
    let pictures = json!({"sessionId":"ct3","harness":"claude","preview":"![before](/tmp/a.png)\n![after](/tmp/b.png)",
        "tags":{"cmux.chief":"d00dfeed","cmux.chief.role":"turn"},"lastTurn":{"turnId":"c","status":"completed"}});
    let e = c.handle_at(&turn_msg(pictures), Instant::now()).unwrap();
    assert_eq!(e.body.as_deref(), Some("2 images"));
}

#[test]
fn a_session_in_a_workspace_tab_names_the_workspace_and_tab() {
    let places = Arc::new(Places::default());
    places.set(PlaceMap::from_workspaces(&json!({"data":{"workspaces":[{"key":"ws_a","title":"Release prep","screens":[{"panes":[{"tabs":[
        {"surface":8,"kind":"conversation","conversation":{"agent_session":{"session":"s1","harness":"claude"}}}]}]}]}]}})));
    let mut c = Classifier::with_places(Arc::clone(&places));
    c.load(&watch());
    let e = c
        .handle(&json!({"method":"_acpmux/permission_pending","params":{"sessionId":"s1","permissionId":"p9","request":{"toolCall":{"title":"git push"}}}}))
        .unwrap();
    assert_eq!(
        (e.workspace.as_deref(), e.workspace_id.as_deref(), e.tab_id.as_deref(), e.place.as_deref()),
        (Some("Release prep"), Some("ws_a"), Some("s8"), Some("cmuxterm-hq"))
    );
}

fn turn(session: Value, seq: u64) -> Value {
    json!({"method":"_acpmux/session_changed","params":{"recordKind":"turn_result","seq":seq,"session":session}})
}

/// The 2026-10-21 flood: a Chief's compactor slots (`$TMPDIR/optchat-compact-<id>/slot-<k>`,
/// harness `claude`, tagged `cmux.chief` role `compactor`) finished a turn every few seconds and
/// each one was pushed as "Claude finished · slot-N".
#[test]
fn chief_compactor_sessions_never_push() {
    let mut c = Classifier::default();
    let t0 = Instant::now();
    let compactor = |k: u64, turn: u64| {
        json!({"sessionId":format!("cmp{k}"),"name":format!("optchat-compact-c39c6f72-warm-{k}"),"harness":"claude",
            "cwd":format!("/private/var/folders/T/optchat-compact-c39c6f72/slot-{k}"),
            "tags":{"cmux.chief":"c39c6f72","cmux.chief.role":"compactor"},"shown":false,
            "lastTurn":{"turnId":format!("t{turn}"),"status":"completed"}})
    };
    for turn in 0..25 {
        assert!(
            c.handle_at(&turn_msg(compactor(turn % 4, turn)), t0 + Duration::from_secs(turn * 3)).is_none()
        );
    }
    assert!(c.due(t0 + Duration::from_secs(600)).is_empty(), "nothing held for later either");
    // An untagged compactor is known by its name or preset, as the Mac's quit census does.
    let untagged = json!({"sessionId":"u1","name":"optchat-compact-x-1","harness":"claude","cwd":"/tmp/x",
        "lastTurn":{"turnId":"a","status":"failed"}});
    assert!(c.handle_at(&turn_msg(untagged), t0).is_none());
    let preset = json!({"sessionId":"u2","name":"n","harness":"optchat-compact-x-slot-0","cwd":"/tmp/y",
        "lastTurn":{"turnId":"a","status":"completed"}});
    assert!(c.handle_at(&turn_msg(preset), t0).is_none());
    // Nor does a Chief session's permission ask.
    assert!(c
        .handle_at(&json!({"method":"_acpmux/permission_pending","params":{"sessionId":"cmp1","permissionId":"px","request":{}}}), t0)
        .is_none());
}

/// A Chief's turn sessions (`cmux.chief`, role `turn`) are how it answers the person: "Chief replied",
/// once per Chief in the window whatever session each turn ran in; their asks push.
#[test]
fn chief_turns_push_as_chief_replied_coalesced_per_chief() {
    let mut c = Classifier::default();
    let t0 = Instant::now();
    let chief_turn = |id: &str, turn: &str| {
        json!({"sessionId":id,"name":format!("optchat-c39c6f72-{id}"),"harness":"claude","cwd":"/Users/me/.cmux/chief",
            "tags":{"cmux.chief":"c39c6f72","cmux.chief.role":"turn"},"lastTurn":{"turnId":turn,"status":"completed"}})
    };
    let first = c.handle_at(&turn_msg(chief_turn("ct1", "a")), t0).unwrap();
    assert_eq!((first.kind.as_str(), first.agent.as_deref()), ("chief", Some("Chief")));
    assert!(c.handle_at(&turn_msg(chief_turn("ct2", "a")), t0 + Duration::from_secs(3)).is_none());
    assert!(c.handle_at(&turn_msg(chief_turn("ct3", "a")), t0 + Duration::from_secs(6)).is_none());
    // The newest held reply goes when the window ends.
    let later = c.due(t0 + TURN_WINDOW);
    assert_eq!(later.iter().map(|e| e.event_id.as_str()).collect::<Vec<_>>(), ["t-ct3-a"]);
    let ask = c
        .handle_at(&json!({"method":"_acpmux/permission_pending","params":{"sessionId":"ct1","permissionId":"cq","request":{}}}), t0)
        .unwrap();
    assert_eq!(ask.kind, "permission");
}

#[test]
fn sub_sessions_and_chief_children_do_not_push_a_finished_turn_but_still_ask() {
    let mut c = Classifier::default();
    let t0 = Instant::now();
    let started = json!({"sessionId":"sub1","harness":"claude-code","cwd":"/x/repo","startedBy":"root","depth":1,
        "lastTurn":{"turnId":"a","status":"completed"}});
    assert!(c.handle_at(&turn_msg(started), t0).is_none());
    let spawned = json!({"sessionId":"sub2","harness":"codex","cwd":"/x/repo","spawnedBy":"root",
        "lastTurn":{"turnId":"a","status":"failed"}});
    assert!(c.handle_at(&turn_msg(spawned), t0).is_none());
    let child = json!({"sessionId":"kid","harness":"claude-code","cwd":"/x/repo","tags":{"mux.parent":"/Users/me/.cmux/chief"},
        "lastTurn":{"turnId":"a","status":"completed"}});
    assert!(c.handle_at(&turn_msg(child), t0).is_none());
    // A question from a sub-session still needs the person.
    let ask = c
        .handle_at(&json!({"method":"_acpmux/permission_pending","params":{"sessionId":"sub1","permissionId":"q1","request":{"toolCall":{"_meta":{"acpmux":{"question":true}}}}}}), t0)
        .unwrap();
    assert_eq!(ask.kind, "question");
}

/// The phone attaches without `visible`, so a link left open after it locks reads as `shown`:
/// a turn that ends then still pushes (the phone hides a banner for the tab it shows itself).
#[test]
fn a_turn_that_ends_while_shown_still_pushes() {
    let mut c = Classifier::default();
    let shown = json!({"sessionId":"s1","harness":"claude-code","cwd":"/x/repo","shown":true,"attached":1,
        "lastTurn":{"turnId":"a","status":"completed"}});
    assert_eq!(c.handle_at(&turn_msg(shown), Instant::now()).unwrap().kind, "completed");
}

#[test]
fn finished_turns_coalesce_per_session_within_the_window() {
    let mut c = Classifier::default();
    let t0 = Instant::now();
    let s = |id: &str, turn: &str, status: &str| json!({"sessionId":id,"harness":"claude-code","cwd":"/x/repo","lastTurn":{"turnId":turn,"status":status}});
    let at = |secs: u64| t0 + Duration::from_secs(secs);
    assert!(c.handle_at(&turn_msg(s("s1", "a", "completed")), t0).is_some());
    // The same session again within the window: held, the newer replacing the older.
    assert!(c.handle_at(&turn_msg(s("s1", "b", "completed")), at(5)).is_none());
    assert!(c.handle_at(&turn_msg(s("s1", "b2", "completed")), at(7)).is_none());
    // An error is its own news, once per window too.
    assert_eq!(c.handle_at(&turn_msg(s("s1", "c", "failed")), at(10)).unwrap().kind, "failed");
    assert!(c.handle_at(&turn_msg(s("s1", "c2", "failed")), at(11)).is_none());
    // Another session is its own.
    assert!(c.handle_at(&turn_msg(s("s2", "a", "completed")), at(5)).is_some());
    assert_eq!(c.next_due(), Some(t0 + TURN_WINDOW));
    assert!(c.due(t0 + TURN_WINDOW - Duration::from_secs(1)).is_empty());
    // When a window ends the newest held turn goes, once.
    let ids = |events: Vec<NotifyEvent>| events.into_iter().map(|e| e.event_id).collect::<Vec<_>>();
    assert_eq!(ids(c.due(t0 + TURN_WINDOW)), ["t-s1-b2"]);
    assert!(c.due(t0 + TURN_WINDOW + Duration::from_secs(1)).is_empty());
    assert_eq!(ids(c.due(at(10) + TURN_WINDOW)), ["t-s1-c2"]);
    assert_eq!(c.next_due(), None);
    // A flushed turn starts a new window; past it the next turn goes at once and a held one is superseded.
    assert!(
        c.handle_at(&turn_msg(s("s1", "d", "completed")), t0 + TURN_WINDOW + Duration::from_secs(5))
            .is_none()
    );
    assert!(
        c.handle_at(&turn_msg(s("s1", "e", "completed")), t0 + TURN_WINDOW * 2 + Duration::from_secs(1))
            .is_some()
    );
    assert_eq!(c.next_due(), None);
    // A held "finished" is dropped once the agent works again or waits on the person.
    assert!(c.handle_at(&turn_msg(s("s3", "a", "completed")), at(100)).is_some());
    assert!(c.handle_at(&turn_msg(s("s3", "b", "completed")), at(101)).is_none());
    let ask = json!({"method":"_acpmux/permission_pending","params":{"sessionId":"s3","permissionId":"q3","request":{}}});
    assert!(c.handle_at(&ask, at(102)).is_some());
    assert!(c.due(at(200)).is_empty());
    assert!(c.handle_at(&turn_msg(s("s4", "a", "completed")), at(100)).is_some());
    assert!(c.handle_at(&turn_msg(s("s4", "b", "completed")), at(101)).is_none());
    let running = json!({"method":"_acpmux/session_changed","params":{"recordKind":"prompt","session":{"sessionId":"s4","harness":"claude-code","cwd":"/x/repo","status":"running"}}});
    assert!(c.handle_at(&running, at(102)).is_none());
    assert!(c.due(at(200)).is_empty());
    // Asks are never coalesced: each one needs an answer.
    for (i, id) in ["p1", "p2", "p3"].iter().enumerate() {
        let ask = json!({"method":"_acpmux/permission_pending","params":{"sessionId":"s1","permissionId":id,"request":{}}});
        assert!(c.handle_at(&ask, at(i as u64)).is_some());
    }
}

fn turn_msg(session: Value) -> Value {
    turn(session, 1)
}

#[test]
fn ids_and_labels_are_sanitized() {
    assert_eq!(event_id("p", &["a b/c\u{0}d"]), "p-abcd");
    assert_eq!(event_id("t", &[&"x".repeat(100)]).len(), 64);
    assert_eq!(label("a\nb\u{202e}  c", 60), "a b c");
}
