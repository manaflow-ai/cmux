use super::*;

#[test]
fn the_token_is_read_bare_or_from_json_and_nothing_else_passes() {
    assert_eq!(parse_token("tok.abc\n").unwrap().0.as_str(), "tok.abc");
    let (token, expires) =
        parse_token(r#"{"access_token": "t1", "expires_at": 1700000000000}"#).unwrap();
    assert_eq!((token.as_str(), expires), ("t1", 1_700_000_000_000));
    assert_eq!(parse_token(r#"{"accessToken": "t2"}"#).unwrap().0.as_str(), "t2");
    for bad in ["", "  ", "two words", r#"{"token": "x"}"#] {
        assert!(parse_token(bad).is_err(), "{bad:?}");
    }
}

/// Team messaging is a feature, not a Labs opt-in: a hub with no `teamMessaging` has it on,
/// and only an explicit `false` turns it off and survives a save.
#[test]
fn team_messaging_is_on_unless_the_config_says_false() {
    let on: MeshRelayConfig =
        serde_json::from_value(json!({"url": "https://hub.example.com"})).unwrap();
    assert!(on.team_messaging);
    assert!(MeshRelayConfig::default().team_messaging);
    assert!(serde_json::to_value(&on).unwrap().get("teamMessaging").is_none());
    let off: MeshRelayConfig =
        serde_json::from_value(json!({"url": "https://hub.example.com", "teamMessaging": false}))
            .unwrap();
    assert!(!off.team_messaging);
    let saved = serde_json::to_value(&off).unwrap();
    assert_eq!(saved["teamMessaging"], false);
    assert!(!serde_json::from_value::<MeshRelayConfig>(saved).unwrap().team_messaging);
}

#[test]
fn only_https_or_loopback_http_with_a_token_command_is_used() {
    let config = |url: &str, cmd: &[&str]| MeshRelayConfig {
        url: url.into(),
        token_command: cmd.iter().map(|s| (*s).to_owned()).collect(),
        team_messaging: false,
        control_from: Vec::new(),
        direct_send: false,
        credential: None,
    };
    let hub = "https://cmux-platform-development.debussy.workers.dev/";
    assert_eq!(
        config(hub, &["mint"]).origin().unwrap(),
        "https://cmux-platform-development.debussy.workers.dev"
    );
    assert!(config("http://127.0.0.1:8787", &["mint"]).origin().is_ok());
    assert!(config("http://hub.example.com", &["mint"]).origin().is_err());
    assert!(config(hub, &[]).origin().is_err());
    assert!(config("not a url", &["mint"]).origin().is_err());
    assert!(config("https://user:secret@hub.example.com", &["mint"]).origin().is_err());
    assert!(config("https://hub.example.com/?access_token=abc", &["mint"]).origin().is_err());
    assert!(config("https://hub.example.com/#t", &["mint"]).origin().is_err());
    assert_eq!(
        config("https://hub.example.com/mesh/", &["mint"]).origin().unwrap(),
        "https://hub.example.com/mesh"
    );
    // A log names the hub's origin only, never its path.
    assert_eq!(
        config("https://hub.example.com/s3cret", &["mint"]).shown(),
        "https://hub.example.com"
    );
}

#[tokio::test]
async fn a_token_command_that_prints_without_end_is_stopped_not_buffered() {
    let config = MeshRelayConfig {
        url: "http://127.0.0.1:9".into(),
        token_command: ["sh", "-c", "yes"].map(str::to_owned).to_vec(),
        team_messaging: false,
        control_from: Vec::new(),
        direct_send: false,
        credential: None,
    };
    let hub = HttpHub::new(&config).unwrap();
    let e = hub.token(true).await.unwrap_err();
    assert!(e.to_string().contains("too much"), "{e}");
}

/// One request to a loopback hub that answers `status` with `body`: the request as read.
async fn one_request(
    status: u16,
    body: &'static str,
) -> (HttpHub, tokio::task::JoinHandle<String>) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let served = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut seen = Vec::new();
        let mut buf = [0u8; 4096];
        loop {
            let n = stream.read(&mut buf).await.unwrap();
            seen.extend_from_slice(&buf[..n]);
            let text = String::from_utf8_lossy(&seen).to_string();
            if let Some((head, rest)) = text.split_once("\r\n\r\n") {
                let length = head
                    .lines()
                    .find_map(|l| {
                        l.to_ascii_lowercase()
                            .strip_prefix("content-length:")
                            .map(|v| v.trim().parse::<usize>().unwrap())
                    })
                    .unwrap_or(0);
                if rest.len() >= length || n == 0 {
                    break;
                }
            }
        }
        let answer = format!(
            "HTTP/1.1 {status} X\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(answer.as_bytes()).await.unwrap();
        String::from_utf8_lossy(&seen).to_string()
    });
    (capacity_hub(port), served)
}

fn capacity_hub(port: u16) -> HttpHub {
    HttpHub::new(&MeshRelayConfig {
        url: format!("http://127.0.0.1:{port}"),
        token_command: ["sh", "-c", "echo cmm_capacity_test_credential"]
            .map(str::to_owned)
            .to_vec(),
        team_messaging: false,
        control_from: Vec::new(),
        direct_send: false,
        credential: None,
    })
    .unwrap()
}

fn report() -> Capacity {
    Capacity {
        host_id: "studio".into(),
        region: "joined".into(),
        capabilities: crate::mesh::CapacityLimits {
            memory_pause: false,
            fork: false,
            gpu: false,
            arch: "arm64".into(),
            os: "macos".into(),
            max_vcpu: 12.0,
            max_mem_gib: 64.0,
        },
        free_vcpu: 9.5,
        free_mem_gib: 40.0,
        free_disk_gib: 300.0,
        sessions_running: 2,
        load: 2.5,
        state: "ready".into(),
    }
}

#[tokio::test]
async fn capacity_posts_the_joined_heartbeat_with_the_machine_credential_and_no_fleet_token() {
    let (hub, served) =
        one_request(200, r#"{"host_id":"mch_1","accepted":true,"reported_at":1}"#).await;
    hub.capacity(&report()).await.unwrap();
    let request = served.await.unwrap();
    let (head, body) = request.split_once("\r\n\r\n").unwrap();
    assert!(head.starts_with("POST /v1/machines/joined/heartbeat HTTP/1.1"), "{head}");
    assert!(
        head.lines()
            .any(|l| l.eq_ignore_ascii_case("authorization: Bearer cmm_capacity_test_credential")),
        "{head}"
    );
    let body: Value = serde_json::from_str(body).unwrap();
    assert_eq!(
        body,
        json!({
            "host_id": "studio",
            "region": "joined",
            "capabilities": {
                "memoryPause": false, "fork": false, "gpu": false,
                "arch": "arm64", "os": "macos", "maxVcpu": 12.0, "maxMemGiB": 64.0
            },
            "free_vcpu": 9.5, "free_mem_gib": 40.0, "free_disk_gib": 300.0,
            "sessions_running": 2, "load": 2.5, "state": "ready"
        })
    );
    assert!(body.get("machine_token").is_none());
}

/// Every connection a hub took, as the calls it read on each; `None` once the client closed it.
type Connections = Arc<std::sync::Mutex<Vec<Option<usize>>>>;

/// A hub that keeps its connections open and never answers its `silent`th call.
async fn keeping_hub(silent: usize) -> (HttpHub, Connections) {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let hub = capacity_hub(listener.local_addr().unwrap().port());
    let connections = Connections::default();
    let taken = connections.clone();
    tokio::spawn(async move {
        let calls = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        while let Ok((mut stream, _)) = listener.accept().await {
            let at = {
                let mut taken = taken.lock().unwrap();
                taken.push(Some(0));
                taken.len() - 1
            };
            let (taken, calls) = (taken.clone(), calls.clone());
            tokio::spawn(async move {
                let (mut seen, mut buf) = (Vec::new(), [0u8; 4096]);
                loop {
                    match stream.read(&mut buf).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => seen.extend_from_slice(&buf[..n]),
                    }
                    // The report's last field ends its body.
                    if !seen.ends_with(br#""ready"}"#) {
                        continue;
                    }
                    seen.clear();
                    *taken.lock().unwrap()[at].as_mut().unwrap() += 1;
                    if calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1 == silent {
                        continue;
                    }
                    let answer = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\n{}";
                    stream.write_all(answer.as_bytes()).await.unwrap();
                }
                taken.lock().unwrap()[at] = None;
            });
        }
    });
    (hub, connections)
}

async fn until(connections: &Connections, want: &[Option<usize>]) {
    for _ in 0..200 {
        if *connections.lock().unwrap() == want {
            return;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("not {want:?} within 2 s: {:?}", connections.lock().unwrap());
}

#[test]
fn a_pause_closes_the_connection_a_report_is_waiting_on() {
    crate::pause_quiet::tests::isolated(
        module_path!(),
        "a_pause_closes_the_connection_a_report_is_waiting_on",
        a_pause_closes_the_connection_a_report_is_waiting_on_body,
    );
}

async fn a_pause_closes_the_connection_a_report_is_waiting_on_body() {
    let (hub, connections) = keeping_hub(2).await;
    let report = report();
    hub.capacity(&report).await.unwrap();
    // The next report goes over the same connection, and its answer is still on its way.
    let next = crate::pause_quiet::report(|| hub.capacity(&report));
    let pause = async {
        until(&connections, &[Some(2)]).await;
        crate::pause_quiet::enter();
        until(&connections, &[None]).await;
        // None is opened before the machine is back.
        tokio::time::sleep(Duration::from_millis(300)).await;
        assert_eq!(*connections.lock().unwrap(), [None]);
        crate::pause_quiet::end_for_test();
    };
    let (sent, ()) = tokio::join!(next, pause);
    sent.unwrap();
    until(&connections, &[None, Some(1)]).await;
}

#[tokio::test]
async fn a_refused_capacity_report_is_one_try_with_the_hubs_code() {
    let (hub, served) = one_request(401, r#"{"code":"machine.unauthorized","message":"no"}"#).await;
    let error = hub.capacity(&report()).await.unwrap_err();
    assert!(error.refused);
    assert_eq!(error.status, Some(401));
    assert_eq!(error.code.as_deref(), Some("machine.unauthorized"));
    // One request: a 401 here asks no new token and sends nothing again.
    served.await.unwrap();
}

#[tokio::test]
async fn invalid_control_operations_are_refused_before_token_or_http() {
    let hub = HttpHub::new(&MeshRelayConfig {
        url: "http://127.0.0.1:9".into(),
        token_command: vec!["/nonexistent/mesh-token-command".into()],
        control_from: vec![],
        direct_send: false,
        credential: None,
        team_messaging: false,
    })
    .unwrap();
    for (kind, op) in [
        (crate::mesh::Kind::Control, None),
        (crate::mesh::Kind::Control, Some("pause")),
        (crate::mesh::Kind::Prompt, Some("start")),
    ] {
        let message = OutMessage {
            to: Default::default(),
            from: Default::default(),
            kind,
            op: op.map(str::to_owned),
            body: String::new(),
            mode: crate::mesh::Mode::Now,
            idempotency_key: "control-invalid".into(),
        };
        let expected = message.validate().unwrap_err();
        let error = hub.send(&message).await.unwrap_err();
        assert!(error.refused);
        assert_eq!(error.message, expected);
    }
}

#[test]
fn a_401_on_a_credential_rotated_since_is_tried_again_with_the_new_one() {
    // A heartbeat sent with the old credential, answered 401 after the rotation saved the new.
    assert!(rotated_since("cmm_old", Some("cmm_new")));
    // The credential on disk is the one refused: a revoke.
    assert!(!rotated_since("cmm_new", Some("cmm_new")));
    // No credential on disk (left, or revoked): nothing to try.
    assert!(!rotated_since("cmm_old", None));
}

#[test]
fn only_a_refused_credential_ends_the_relay() {
    assert!(answer(401, br#"{"code": "mesh.unauthorized"}"#).unwrap_err().ends_relay());
    assert!(answer(401, br#"{"code": "machine.revoked"}"#).unwrap_err().ends_relay());
    assert!(answer(403, b"").unwrap_err().ends_relay());
    // A duplicate name or another bad heartbeat is tried again, not the end of the relay.
    assert!(!answer(400, br#"{"code": "mesh.bad_request"}"#).unwrap_err().ends_relay());
    assert!(!answer(409, b"").unwrap_err().ends_relay());
    assert!(!answer(429, b"").unwrap_err().ends_relay());
    assert!(HubError::refused("no token command").ends_relay());
}

fn from(daemon: Option<&str>, user: Option<&str>) -> crate::mesh::Sender {
    crate::mesh::Sender {
        daemon_id: daemon.map(str::to_owned),
        user: user.map(str::to_owned),
        // Claims a sender makes about itself, never authority.
        name: Some("u1".into()),
        host: Some("u1".into()),
        ..Default::default()
    }
}

#[test]
fn control_sender_allowlist_uses_only_the_stamped_daemon_and_selected_ops() {
    let d1 = from(Some("d1"), None);
    let default: MeshControlFrom = serde_json::from_value(json!({"daemonId":"d1"})).unwrap();
    for op in ["start", "resume", "stop"] {
        assert!(default.allows(&d1, None, op));
    }
    let all: MeshControlFrom = serde_json::from_value(json!({"daemonId":"d1", "ops":[]})).unwrap();
    let round_trip: MeshControlFrom =
        serde_json::from_value(serde_json::to_value(&all).unwrap()).unwrap();
    assert!(!round_trip.allows(&d1, None, "start"));
    assert!(!all.allows(&d1, None, "start"));
    assert!(!all.allows(&from(Some("d2"), None), None, "start"));
    let resume = MeshControlFrom {
        daemon_id: "d1".into(),
        ops: vec!["resume".into()],
        ..Default::default()
    };
    assert!(resume.allows(&d1, None, "resume"));
    assert!(!resume.allows(&d1, None, "stop"));
    assert!(!MeshControlFrom::default().allows(&d1, None, "start"));
    assert!(!MeshControlFrom { ops: vec![], ..Default::default() }.allows(
        &from(Some(""), None),
        None,
        "start"
    ));
    // A daemonId entry never matches on the person alone.
    assert!(!default.allows(&from(Some("d2"), Some("u1")), Some("u1"), "start"));
}

#[test]
fn same_user_allows_only_the_hub_stamped_person_this_machine_recorded() {
    let entry: MeshControlFrom = serde_json::from_value(json!({"sameUser": true})).unwrap();
    // What a join wrote before `maxPolicy`: the same grant, held to `ask`.
    assert!(entry.is_unmarked_join_entry());
    assert_eq!(entry, MeshControlFrom { max_policy: None, ..MeshControlFrom::same_user() });
    // Same person, any of its daemons: allowed for every lifecycle op.
    for op in ["start", "resume", "stop"] {
        assert!(entry.allows(&from(Some("d9"), Some("u1")), Some("u1"), op), "{op}");
    }
    assert!(!entry.allows(&from(Some("d9"), Some("u1")), Some("u1"), "delete"));
    // A read of one session goes to the same person's other machine, never to another's.
    assert!(entry.allows(&from(Some("d9"), Some("u1")), Some("u1"), "read"));
    assert!(!entry.allows(&from(Some("d9"), Some("u2")), Some("u1"), "read"));
    assert!(!entry.allows(&from(Some("d9"), Some("u1")), None, "read"));
    // Another person is refused.
    assert!(!entry.allows(&from(Some("d9"), Some("u2")), Some("u1"), "start"));
    // No recorded person here (an old join, or the hub sent no userId) grants nothing.
    assert!(!entry.allows(&from(Some("d9"), Some("u1")), None, "start"));
    assert!(!entry.allows(&from(Some("d9"), Some("")), Some(""), "start"));
    // A sender the hub stamped with no person is refused.
    assert!(!entry.allows(&from(Some("d9"), None), Some("u1"), "start"));
    // An explicit empty ops list grants nothing.
    let none: MeshControlFrom =
        serde_json::from_value(json!({"sameUser": true, "ops": []})).unwrap();
    assert!(!none.allows(&from(Some("d9"), Some("u1")), Some("u1"), "start"));
    assert!(!none.allows(&from(Some("d9"), Some("u1")), Some("u1"), "read"));
    let round_trip: MeshControlFrom =
        serde_json::from_value(serde_json::to_value(&none).unwrap()).unwrap();
    assert_eq!(round_trip, none);
    // Without `sameUser` the person is no authority.
    let off: MeshControlFrom = serde_json::from_value(json!({"sameUser": false})).unwrap();
    assert!(!off.allows(&from(Some("d9"), Some("u1")), Some("u1"), "start"));
    assert_eq!(
        serde_json::to_value(MeshControlFrom::same_user()).unwrap(),
        json!({"sameUser": true, "ops": ["start", "resume", "stop"], "maxPolicy": "approve-all"})
    );
}

#[test]
fn a_controls_policy_cap_is_the_widest_its_granting_entries_name_and_ask_by_default() {
    use crate::config::PermissionPolicy as P;
    use crate::mesh_relay_config::control_cap;
    let entry = |v: serde_json::Value| serde_json::from_value::<MeshControlFrom>(v).unwrap();
    let by_daemon = entry(json!({"daemonId": "d9"}));
    assert_eq!(by_daemon.policy_cap(), P::Ask, "omitted is ask");
    let sender = from(Some("d9"), Some("u1"));
    assert_eq!(
        control_cap(std::slice::from_ref(&by_daemon), &sender, Some("u1"), "start"),
        Some(P::Ask)
    );
    let edits = entry(json!({"daemonId": "d9", "maxPolicy": "approve-edits"}));
    let entries = [by_daemon.clone(), edits, MeshControlFrom::same_user()];
    assert_eq!(control_cap(&entries, &sender, Some("u1"), "start"), Some(P::ApproveAll));
    // Only entries that grant the op to this sender count.
    assert_eq!(control_cap(&entries, &sender, Some("u2"), "start"), Some(P::ApproveEdits));
    assert_eq!(control_cap(&entries, &from(Some("d8"), Some("u2")), Some("u1"), "start"), None);
    // A value this build does not know reads as ask.
    assert_eq!(entry(json!({"daemonId": "d9", "maxPolicy": "rocket"})).policy_cap(), P::Ask);
    // `yolo` is approve-all's alias, not an unknown value.
    assert_eq!(entry(json!({"daemonId": "d9", "maxPolicy": "yolo"})).policy_cap(), P::ApproveAll);
    assert!(!MeshControlFrom::same_user().is_unmarked_join_entry());
}

#[test]
fn a_malformed_answer_logs_none_of_its_values() {
    let reply = json!({"daemonId": "inst_1", "ttlSeconds": "Bearer abc.def"});
    let e = decode::<HeartbeatReply>(reply).unwrap_err();
    assert!(!e.to_string().contains("abc.def"), "{e}");
}

#[test]
fn a_hub_error_logs_no_free_text_from_the_answer() {
    let e =
        answer(400, br#"{"code": "mesh.bad_request", "message": "Bearer abc.def"}"#).unwrap_err();
    assert!(!e.to_string().contains("abc.def"), "{e}");
    assert_eq!(e.code.as_deref(), Some("mesh.bad_request"));
    // A code outside the hub's families or shape is dropped: it could be a token.
    let e = answer(400, br#"{"code": "eyJhbGciOi.abc.def"}"#).unwrap_err();
    assert!(!e.to_string().contains("abc.def") && e.code.is_none(), "{e}");
    let e = answer(400, br#"{"code": "Bearer abc.def ghi"}"#).unwrap_err();
    assert!(!e.to_string().contains("abc.def") && e.code.is_none(), "{e}");
}

#[test]
fn a_hub_code_this_client_never_listed_still_reaches_the_person() {
    // The 429 a full inbox answers, and any code the hub adds later, name themselves instead of
    // a bare status (both hid behind a list of known codes on 2026-11-24).
    let e = answer(429, br#"{"code": "mesh.queue_full"}"#).unwrap_err();
    assert_eq!(e.code.as_deref(), Some("mesh.queue_full"));
    assert!(e.to_string().contains("the hub answered 429 mesh.queue_full"), "{e}");
    assert!(!e.refused, "a full queue is worth retrying");
    assert_eq!(
        answer(400, br#"{"code": "mesh.schema_refused"}"#).unwrap_err().code.as_deref(),
        Some("mesh.schema_refused")
    );
    for bad in ["mesh.", "mesh.Queue", "mesh.a.b", "other.queue_full", "mesh.queue-full"] {
        let body = format!(r#"{{"code": "{bad}"}}"#);
        assert!(answer(400, body.as_bytes()).unwrap_err().code.is_none(), "{bad}");
    }
    let long = format!(r#"{{"code": "mesh.{}"}}"#, "a".repeat(49));
    assert!(answer(400, long.as_bytes()).unwrap_err().code.is_none());
}

#[test]
fn the_hubs_refusals_say_whether_to_try_again() {
    let e = answer(404, br#"{"code": "mesh.unknown_recipient", "message": "no"}"#).unwrap_err();
    assert!(e.refused && e.code.as_deref() == Some("mesh.unknown_recipient"), "{e:?}");
    let e = answer(429, br#"{"code": "mesh.rate_limited", "retryAfterSeconds": 7}"#).unwrap_err();
    assert!(!e.refused && e.retry_after == Some(Duration::from_secs(7)), "{e:?}");
    assert!(!answer(503, b"").unwrap_err().refused);
    let e =
        answer(409, br#"{"code": "mesh.ambiguous", "candidates": [{"host": "a"}]}"#).unwrap_err();
    assert_eq!(e.candidates, Some(json!([{"host": "a"}])));
    assert_eq!(answer(200, br#"{"ok": 1}"#).unwrap(), json!({"ok": 1}));
}
